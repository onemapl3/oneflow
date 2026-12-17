from collections import Counter, OrderedDict, deque
from contextlib import contextmanager
import http.client
import json
import os
import queue
import re
import select
import socket
import tempfile
import threading
import time
from urllib.parse import urlsplit

PREFIX = "/api/model/openai/"
API = "api.openai.com"
AUTH = "auth.openai.com"
ROUTES = {
    ("GET", "v1/models"): (API, "/v1/models", 0),
    ("POST", "v1/responses"): (API, "/v1/responses", 4 * 1024**2),
    ("POST", "oauth/token"): (AUTH, "/api/accounts/oauth/token", 16 * 1024),
    ("POST", "oauth/revoke"): (AUTH, "/api/accounts/oauth/revoke", 16 * 1024),
    ("GET", "jwks.json"): (AUTH, "/.well-known/jwks.json", 0),
}
ERRORS = {401: "unauthorized", 404: "not found", 413: "too large", 429: "rate limited",
          502: "upstream unreachable", 503: "model route off", 504: "upstream timeout"}
MAX_REPLY = 2 * 1024**2
BLOCK = 32768
# The official relay (relay.py OFFICIAL): the limits per caller below count a whole space as one caller (a space may
# have up to 50 devices).
OFFICIAL = os.environ.get("PUBFLOW_OFFICIAL_RELAY") == "1"


class Rejected(Exception):
    def __init__(self, code):
        self.code = code


class Window:
    """One sliding window per key, ordered by last use to expire idle keys."""
    def __init__(self, limit, seconds):
        self.limit = limit
        self.seconds = seconds
        self.keys = OrderedDict()

    def available(self, key, now):
        cutoff = now - self.seconds
        while self.keys and next(iter(self.keys.values()))[-1] <= cutoff:
            self.keys.popitem(last=False)
        times = self.keys.get(key)
        if times:
            while times[0] <= cutoff:
                times.popleft()
        return not times or len(times) < self.limit

    def record(self, key, now):
        self.keys.setdefault(key, deque()).append(now)
        self.keys.move_to_end(key)


guard = threading.Lock()
active = Counter()
site = Window(60, 60)
api_minute = Window(30, 60)
api_hour = Window(300, 3600)
login_minute = Window(10, 60)
auth_failures = Window(20, 60)


def deny_identity(ip):
    with guard:
        now = time.monotonic()
        if not auth_failures.available(ip, now):
            raise Rejected(429)
        auth_failures.record(ip, now)
    raise Rejected(401)


@contextmanager
def admission(identity, host):
    windows = [(site, None)]
    if host == API:
        windows.extend(((api_minute, identity), (api_hour, identity)))
    else:
        windows.append((login_minute, identity))
    with guard:
        now = time.monotonic()
        if (sum(active.values()) >= 8 or active[identity] >= 3 or
                not all(w.available(k, now) for w, k in windows)):
            raise Rejected(429)
        active[identity] += 1
        for w, k in windows:
            w.record(k, now)
    try:
        yield
    finally:
        with guard:
            active[identity] -= 1
            if not active[identity]:
                del active[identity]


def forward_headers(headers, host):
    result = {}
    for name in ("Content-Type", "Accept"):
        value = headers.get(name)
        if value is not None and "\r" not in value and "\n" not in value:
            result[name] = value
    values = headers.get_all("X-Upstream-Authorization", [])
    if values and (len(values) != 1 or not re.fullmatch(r"Bearer [^\s\x00-\x1f\x7f]+", values[0])):
        raise Rejected(401)
    if host == API:
        if not values or values[0][7:] == headers["Authorization"][7:].strip():
            raise Rejected(401)
        result["Authorization"] = values[0]
    return result


def read_body(handler, limit, deadline):
    lengths = handler.headers.get_all("Content-Length", [])
    encodings = handler.headers.get_all("Transfer-Encoding", [])
    if encodings:
        if lengths or [v.lower() for v in encodings] != ["chunked"]:
            raise Rejected(413)
    elif len(lengths) > 1 or not re.fullmatch("[0-9]{1,20}", lengths[0] if lengths else "0"):
        raise Rejected(413)

    if not encodings:
        size = int(lengths[0]) if lengths else 0
        if size > limit:
            raise Rejected(413)
        if size == 0:
            return b""

    # Bound slow uploads, including a chunk header sent one byte at a time.
    def expire():
        try:
            handler.connection.shutdown(socket.SHUT_RD)
        except OSError:
            pass

    timer = threading.Timer(max(0, deadline - time.monotonic()), expire)
    timer.start()
    try:
        if not encodings:
            body = handler.rfile.read(size)
            if len(body) != size:
                raise Rejected(413)
            return body
        body = bytearray()
        while True:
            line = handler.rfile.readline(1024)
            size_hex = line[:-2].split(b";", 1)[0]
            if not line.endswith(b"\r\n") or not re.fullmatch(b"[a-fA-F0-9]{1,16}", size_hex):
                raise Rejected(413)
            size = int(size_hex, 16)
            if size == 0:
                # Consume trailers so a client disconnect stays visible to the socket monitor.
                left = 16384
                while left > 0:
                    trailer = handler.rfile.readline(left)
                    if trailer == b"\r\n":
                        return body
                    if not trailer.endswith(b"\r\n"):
                        break
                    left -= len(trailer)
                raise Rejected(413)
            if size > limit - len(body):
                raise Rejected(413)
            chunk = handler.rfile.read(size)
            if len(chunk) != size or handler.rfile.read(2) != b"\r\n":
                raise Rejected(413)
            body.extend(chunk)
    finally:
        timer.cancel()
        if time.monotonic() >= deadline:
            raise Rejected(504)


def connection(host):
    proxy = os.environ.get("PUBFLOW_MODEL_UPSTREAM_PROXY")
    if not proxy:
        return http.client.HTTPSConnection(host, timeout=10)
    url = urlsplit(proxy)
    if url.scheme != "http" or not url.hostname:
        raise ValueError("invalid proxy")
    conn = http.client.HTTPSConnection(url.hostname, url.port or 80, timeout=10)
    conn.set_tunnel(host, 443)
    return conn


class Upstream:
    """Blocking HTTP reads on a producer thread let the handler cancel or send heartbeats."""
    def __init__(self):
        self.events = queue.Queue(maxsize=2)
        self.stopped = threading.Event()
        self.lock = threading.Lock()
        self.conn = None
        self.sock = None

    def put(self, kind, value=None):
        while not self.stopped.is_set():
            try:
                self.events.put((kind, value), timeout=0.25)
                return
            except queue.Full:
                pass
        raise ConnectionAbortedError

    def stop(self):
        self.stopped.set()
        with self.lock:
            sock = self.sock or (self.conn and self.conn.sock)
            if sock:
                try:
                    sock.shutdown(socket.SHUT_RDWR)
                except OSError:
                    pass

    def run(self, method, host, path, headers, body):
        conn = None
        try:
            conn = connection(host)
            with self.lock:
                if self.stopped.is_set():
                    return
                self.conn = conn
            conn.connect()
            with self.lock:
                if self.stopped.is_set():
                    return
                self.sock = conn.sock
            self.put("connected")
            # Absolute deadlines are enforced by the handler, including while reading headers.
            conn.sock.settimeout(180)
            conn.putrequest(method, path, skip_accept_encoding=True)
            for name, value in headers.items():
                conn.putheader(name, value)
            if method == "POST":
                conn.putheader("Content-Length", str(len(body)))
            conn.endheaders(body)
            asked_stream = "text/event-stream" in headers.get("Accept", "").lower()
            with conn.getresponse() as response:
                headers = {k: v for k in ("Content-Type", "Retry-After")
                           if (v := response.getheader(k)) is not None and "\r" not in v and "\n" not in v}
                kind = headers.get("Content-Type", "").partition(";")[0].strip().lower()
                if not kind and asked_stream and response.status == 200:
                    headers["Content-Type"] = kind = "text/event-stream"
                streaming = kind == "text/event-stream"
                if streaming:
                    self.put("stream", (response.status, headers))
                    while chunk := response.read1(BLOCK):
                        self.put("bytes", chunk)
                    if response.length:
                        raise EOFError
                    self.put("end")
                else:
                    if response.length is not None and response.length > MAX_REPLY:
                        raise ValueError("oversized reply")
                    data = response.read(MAX_REPLY + 1)
                    if len(data) > MAX_REPLY or response.length:
                        raise ValueError("invalid reply length")
                    self.put("reply", (response.status, headers, data))
        except Exception as error:
            if not self.stopped.is_set():
                try:
                    self.put("failure", 504 if isinstance(error, TimeoutError) else 502)
                except ConnectionAbortedError:
                    pass
        finally:
            if conn:
                conn.close()


class Response:
    def __init__(self, handler):
        self.handler = handler
        self.status = 0
        self.size = 0
        self.deadline = None

    def set_write_timeout(self):
        if self.deadline is not None:
            left = self.deadline - time.monotonic()
            if left <= 0:
                raise Rejected(504)
            self.handler.connection.settimeout(left)

    def fail(self, error):
        # Once SSE headers are visible, closing without the final chunk signals failure.
        if self.status:
            return
        code = error.code if isinstance(error, Rejected) else 502
        body = json.dumps({"error": ERRORS[code]}).encode()
        self.deadline = None
        try:
            self.handler.connection.settimeout(1)
            self.send(code, {"Content-Type": "application/json"}, body)
        except OSError:
            pass

    def start(self, code, headers, size=None, upstream=False):
        h = self.handler
        self.set_write_timeout()
        self.status = code
        h.send_response_only(code)
        for name, value in headers.items():
            h.send_header(name, value)
        h.send_header("Cache-Control", "no-store, no-transform")
        h.send_header("Connection", "close")
        if upstream:
            h.send_header("X-OneFlow-Proxy-Upstream", "1")
        if size is None:
            h.send_header("Transfer-Encoding", "chunked")
            h.send_header("X-Accel-Buffering", "no")
        else:
            h.send_header("Content-Length", str(size))
        h.end_headers()
        h.wfile.flush()

    def send(self, code, headers, body, upstream=False):
        self.start(code, headers, len(body), upstream)
        if self.handler.command != "HEAD":
            self.set_write_timeout()
            self.handler.wfile.write(body)
            self.size += len(body)

    def chunk(self, data):
        self.set_write_timeout()
        self.handler.wfile.write(b"%x\r\n" % len(data) + data + b"\r\n")
        self.handler.wfile.flush()
        self.size += len(data)


# Buffer only the unfinished SSE event so an idle comment cannot split a data line
# or dispatch a partially received event. Large individual events spill to disk.
def stream_bytes(reply, pending, tail, block):
    data = tail + block
    end = 0
    for separator in (b"\r\n\r\n", b"\n\n", b"\r\r", b"\n\r\n", b"\n\r"):
        offset = data.rfind(separator)
        if offset >= 0:
            end = max(end, offset + len(separator))
    if end:
        if pending.tell():
            pending.seek(0)
            while piece := pending.read(BLOCK):
                reply.chunk(piece)
            pending.seek(0)
            pending.truncate()
        reply.chunk(data[:end])
    rest = data[end:]
    pending.write(rest[:-3])
    return rest[-3:]


def exchange(handler, reply, route, headers, body, start):
    host, path, _ = route
    source = Upstream()
    reader = threading.Thread(target=source.run, args=(handler.command, host, path, headers, body), daemon=True)
    deadline = min(start + 25, time.monotonic() + 10)
    heartbeat = None
    tail = b""
    reader.start()
    try:
        with tempfile.SpooledTemporaryFile(max_size=256 * 1024) as pending:
            while True:
                now = time.monotonic()
                if now >= deadline:
                    raise Rejected(504)
                if select.select([handler.connection], [], [], 0)[0] and not handler.connection.recv(1, socket.MSG_PEEK):
                    raise ConnectionAbortedError
                if heartbeat is not None and now >= heartbeat:
                    reply.chunk(b": keepalive\n\n")
                    heartbeat = now + 15
                try:
                    kind, value = source.events.get(timeout=min(0.25, deadline - now))
                except queue.Empty:
                    continue
                if kind == "connected":
                    deadline = start + 25
                elif kind == "stream":
                    deadline = start + 180
                    reply.deadline = deadline
                    reply.start(*value, upstream=True)
                    heartbeat = time.monotonic() + 15
                elif kind == "bytes":
                    tail = stream_bytes(reply, pending, tail, value)
                    heartbeat = time.monotonic() + 15
                elif kind == "end":
                    pending.seek(0)
                    while piece := pending.read(BLOCK):
                        reply.chunk(piece)
                    if tail:
                        reply.chunk(tail)
                    reply.chunk(b"")
                    return
                elif kind == "reply":
                    reply.deadline = deadline
                    reply.send(*value, upstream=True)
                    return
                else:
                    raise Rejected(value)
    except Exception as error:
        reply.fail(error)
    finally:
        source.stop()
        # End the downstream exchange even if DNS or the TLS handshake is still unwinding.
        try:
            handler.connection.shutdown(socket.SHUT_WR)
        except OSError:
            pass
        # Keep the admission slot until the cancelled producer has actually exited.
        reader.join()


def handle(handler, data_dir, *, lan):
    start = time.monotonic()
    # BaseHTTPRequestHandler normalizes leading double slashes in handler.path.
    path = handler.requestline.split()[1].partition("?")[0]
    suffix = path[len(PREFIX):] if path.startswith(PREFIX) else ""
    route = ROUTES.get((handler.command, suffix))
    reply = Response(handler)
    identity = "-"
    handler.close_connection = True
    try:
        if lan:
            raise Rejected(404)
        if os.path.exists(os.path.join(data_dir, "model-proxy.disabled")):
            raise Rejected(503)
        if not route:
            raise Rejected(404)
        if not handler.auth("device", "worker", reply_on_failure=False):
            deny_identity(handler.source_ip())
        # Counted against the space's month like a download (its posts already handed in still get their topics).
        if handler.over("down"):
            reply.status = 429
            return
        identity = (OFFICIAL and handler.account) or handler.device or handler.pub
        with admission(identity, route[0]):
            body = read_body(handler, route[2], start + 25)
            headers = forward_headers(handler.headers, route[0])
            exchange(handler, reply, route, headers, body, start)
    except Exception as error:
        reply.fail(error)
    finally:
        # Only log known paths/methods. Unmatched input, including query strings, may contain secrets.
        method = handler.command if handler.command in {"GET", "POST", "PUT", "DELETE", "HEAD", "OPTIONS", "PATCH"} else "-"
        print(method, path if route else "/api/model/*", reply.status, round((time.monotonic() - start) * 1000),
              reply.size, identity, flush=True)
