#!/usr/bin/env python3
"""The official relay, on this machine: a fresh relay opened the way an official one is (official-limits.conf,
signing up open), with Apple played by fake_apple.py, for the App's sign-in tests and a stranger's whole path.

  python3 ops/tests/official_local.py --audiences <bundle ids, comma separated> --services-id <Services ID>
                                      [--port 18091] [--lan [HOST]] [--sub S] [--info FILE]

Runs until stopped (Ctrl-C, SIGTERM, SIGHUP); then its relay, its servers, its temporary folder and the info file are
gone. Prints, and writes to --info as JSON once ready:
  relay    <public>/api/   what the App talks to (the relay behind a door on --port, as the official one is behind Caddy)
  apple    port + 1        fake_apple.py: /auth/keys, /auth/authorize (where the Mac's sign-in goes), POST /sign, /subject
  control  port + 2        GET / this info again; POST /fill (below)
  owner                    the owner's space made at start: its devices, 发布机 and project, for checking that a
                           stranger sees none of them
--port 0 takes free ports. Only 127.0.0.1 listens, unless --lan: then 0.0.0.0, and the addresses are the Mac's address
on the network (or HOST), so a phone on the same Wi-Fi signs in too. Plain HTTP: the App's test build has to allow it.

POST /fill {"sub": <Apple account> | "space": <space id>, "month": true|false, "store": true|false}
  makes that stranger's month (30 GB) or long-term storage (300 MB) full (true) or empty again (false) at once,
  without moving the bytes; both full when neither is named. The relay restarts behind the door for it (a second or
  so; connections wait for it). Answers {"space", "month", "store"}: the bytes counted now.
"""
import argparse, gzip, hashlib, hmac, json, os, re, secrets, shutil, signal, socket, sqlite3, subprocess, sys, tempfile
import threading, time, urllib.error, urllib.request
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HERE = os.path.dirname(os.path.abspath(__file__))
RELAY = os.path.join(HERE, "..", "relay")
sys.path.insert(0, HERE)
from fake_apple import FakeApple  # noqa: E402

FILLER = ".official-local-fill"  # a sparse file in the space's projects: its size counts, it takes no disk
STOP = threading.Event()  # set by SIGTERM, SIGINT, SIGHUP, from the very start


def official_env():
    """The official relay's environment from official-limits.conf, signing up opened (its commented lines too)."""
    env = {}
    with open(os.path.join(RELAY, "official-limits.conf")) as f:
        for line in f:
            m = re.match(r"#?Environment=(PUBFLOW_\w+)=(.+)$", line.strip())
            if m:
                env[m.group(1)] = m.group(2)
    return env


def lan_address():
    for ifc in ("en0", "en1"):
        try:
            out = subprocess.run(["ipconfig", "getifaddr", ifc], capture_output=True, text=True, timeout=5).stdout.strip()
        except (OSError, subprocess.SubprocessError):
            out = ""
        if out:
            return out
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
        s.connect(("192.0.2.1", 9))  # no packet is sent: only picks the address the network route would use
        return s.getsockname()[0]


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def mask(text):
    return re.sub(r"(pf[sdw]_|ticket=|eyJ)[A-Za-z0-9_.-]+", r"\1…", text)


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *a, **k):
        return None


opener = urllib.request.build_opener(NoRedirect)


class Local:
    def __init__(self, a):
        self.a, self.stopped, self.restart = a, STOP, threading.Lock()
        self.restarting, self.relay, self.owner, self.servers, self.door = False, None, None, [], None
        self.host = (a.lan if a.lan != "auto" else lan_address()) if a.lan else "127.0.0.1"
        self.bind = "0.0.0.0" if a.lan else "127.0.0.1"
        self.apple = FakeApple(a.sub)  # makes its key: a few seconds
        self.tmp = None

    def setup(self):
        """Its folder, the owner's keys (as hashes), fake Apple, the door, the control; then the relay's environment."""
        a = self.a
        self.tmp = tempfile.mkdtemp(prefix="pf-official-")
        self.data, cred = os.path.join(self.tmp, "data"), os.path.join(self.tmp, "cred")
        os.makedirs(cred)
        # The owner's two keys of old (a Mac, a phone): only their hashes are written, as on the server.
        self.owner_keys = {"worker": "wk-" + secrets.token_urlsafe(24), "device": "dev-" + secrets.token_urlsafe(24)}
        with open(os.path.join(cred, "tokens.json"), "w") as f:
            json.dump({k: hashlib.sha256(v.encode()).hexdigest() for k, v in self.owner_keys.items()}, f)
        self.inner = free_port()

        def p(n):
            return 0 if a.port == 0 else a.port + n
        apple_srv = self.serve(self.apple.server(self.bind, p(1)))
        self.door = socket.create_server((self.bind, p(0)))
        control = self.serve(ThreadingHTTPServer((self.bind, p(2)), self.control_handler()))
        self.public = f"http://{self.host}:{self.door.getsockname()[1]}"
        self.apple_url = f"http://{self.host}:{apple_srv.server_port}"
        self.control_url = f"http://{self.host}:{control.server_port}"
        env = official_env()
        self.month_limit = float(env["PUBFLOW_ACCOUNT_MONTH_GB"]) * 1e9
        self.store_limit = float(env["PUBFLOW_SPACE_STORE_MB"]) * 1e6
        self.env = {k: v for k, v in os.environ.items() if not k.startswith("PUBFLOW_")}
        self.env.update(env, PUBFLOW_TRAFFIC_FILE=os.path.join(self.tmp, "traffic.json"), PUBFLOW_RELAY_DATA=self.data,
                        PUBFLOW_RELAY_PORT=str(self.inner), CREDENTIALS_DIRECTORY=cred, PUBFLOW_PUBLIC_URL=self.public,
                        PUBFLOW_APPLE_AUDIENCES=a.audiences, PUBFLOW_APPLE_SERVICES_ID=a.services_id,
                        PUBFLOW_APPLE_KEYS_URL=f"http://127.0.0.1:{apple_srv.server_port}/auth/keys",
                        PUBFLOW_APPLE_AUTHORIZE_URL=self.apple_url + "/auth/authorize")
        floor = float(env.get("PUBFLOW_DISK_FLOOR_GB") or 0) * 1e9
        if shutil.disk_usage(self.tmp).free < floor + 1e9:
            print(f"warning: under {floor / 1e9 + 1:g} GB free here; the relay will refuse long-term writes (disk_full)",
                  flush=True)

    def serve(self, srv):
        srv.daemon_threads = True
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        self.servers.append(srv)
        return srv

    # ---------------------------------------------------------------- the relay, behind its door

    def start_relay(self):
        log = open(os.path.join(self.tmp, "relay.log"), "ab")
        self.relay = subprocess.Popen([sys.executable, os.path.join(RELAY, "relay.py")], env=self.env, stdout=log,
                                      stderr=log)
        log.close()
        for _ in range(150):
            try:
                urllib.request.urlopen(f"http://127.0.0.1:{self.inner}/api/health", timeout=1).close()
                return
            except OSError:
                if self.relay.poll() is not None:
                    break
                time.sleep(0.1)
        raise RuntimeError("the relay did not start:\n" + self.relay_log())

    def stop_relay(self):
        if self.relay and self.relay.poll() is None:
            self.relay.terminate()
            try:
                self.relay.wait(15)
            except subprocess.TimeoutExpired:
                self.relay.kill()
                self.relay.wait()

    def relay_log(self):
        try:
            with open(os.path.join(self.tmp, "relay.log"), errors="replace") as f:
                return mask("".join(f.readlines()[-20:]))
        except OSError:
            return ""

    def open_door(self):
        """Each connection to the door is piped to the relay; while the relay restarts (POST /fill) it waits for it."""
        def pipe(src, dst):
            try:
                while True:
                    b = src.recv(65536)
                    if not b:
                        break
                    dst.sendall(b)
            except OSError:
                pass
            try:
                dst.shutdown(socket.SHUT_WR)
            except OSError:
                pass

        def one(conn):
            inner = None
            for _ in range(300):
                try:
                    inner = socket.create_connection(("127.0.0.1", self.inner), timeout=5)
                    inner.settimeout(None)
                    break
                except OSError:
                    if self.stopped.is_set():
                        break
                    time.sleep(0.1)
            if inner:
                t = threading.Thread(target=pipe, args=(inner, conn), daemon=True)
                t.start()
                pipe(conn, inner)
                t.join()
                inner.close()
            conn.close()

        def accept():
            while not self.stopped.is_set():
                try:
                    conn, _ = self.door.accept()
                except OSError:
                    return
                threading.Thread(target=one, args=(conn,), daemon=True).start()
        threading.Thread(target=accept, daemon=True).start()

    def call(self, method, path, tok, body=None, headers=None):
        h = dict(headers or {}, Authorization="Bearer " + tok)
        if isinstance(body, dict):
            body = json.dumps(body, ensure_ascii=False).encode()
            h.setdefault("Content-Type", "application/json")
        req = urllib.request.Request(f"http://127.0.0.1:{self.inner}/api/" + path, data=body, headers=h, method=method)
        try:
            with opener.open(req, timeout=30) as r:
                return r.status, json.loads(r.read() or b"{}")
        except urllib.error.HTTPError as e:
            return e.code, {}

    # ---------------------------------------------------------------- the owner's space

    def seed_owner(self):
        wk, dev = self.owner_keys["worker"], self.owner_keys["device"]
        st, mac = self.call("POST", "space/enroll", wk, {"name": "主人的 Mac mini", "kind": "macmini", "deviceKey": "dk-owner-mac"})
        st2, _ = self.call("POST", "space/enroll", dev, {"name": "主人的 iPhone", "kind": "iphone", "deviceKey": "dk-owner-phone"})
        st3, _ = self.call("POST", "worker/heartbeat", wk, {"name": "主人的 Mac mini", "kind": "macmini"})
        cat = {"id": "owner-project-1", "name": "主人的项目", "revision": 1, "items": [], "collections": [], "drafts": []}
        st4, _ = self.call("PUT", "space/projects/owner-project-1", mac.get("token", ""), gzip.compress(json.dumps(cat).encode()),
                           {"Content-Type": "application/json", "Content-Encoding": "gzip"})
        if [st, st2, st3, st4] != [200] * 4:
            raise RuntimeError(f"making the owner's space: {[st, st2, st3, st4]}\n" + self.relay_log())
        tok = mac["token"]
        devices = self.call("GET", "space/devices", tok)[1]
        projects = self.call("GET", "space/projects", tok)[1]
        db = sqlite3.connect(f"file:{os.path.join(self.data, 'registry.sqlite3')}?mode=ro", uri=True)
        try:
            pub = db.execute("SELECT id, name FROM publishers WHERE id=(SELECT value FROM meta WHERE key='owner')").fetchone()
        finally:
            db.close()
        pubs = {p["id"]: {"id": p["id"], "name": p["name"]} for p in devices.get("publishers", [])}
        pubs.setdefault(pub[0], {"id": pub[0], "name": "主人的 Mac mini"})
        self.owner = {"space": mac["space"]["id"],
                      "devices": [{k: d[k] for k in ("id", "name", "kind")} for d in devices.get("devices", [])],
                      "publishers": list(pubs.values()),
                      "projects": [{"id": p["id"], "name": p["name"]} for p in projects.get("projects", [])]}

    # ---------------------------------------------------------------- what the tests get

    def info(self):
        with self.apple.lock:
            sub = self.apple.sub
        return {"relay": self.public + "/api/", "public": self.public, "apple": self.apple_url + "/",
                "control": self.control_url + "/", "lan": bool(self.a.lan), "audiences": self.a.audiences.split(","),
                "servicesId": self.a.services_id, "sub": sub, "owner": self.owner, "dir": self.tmp,
                "relayPid": self.relay.pid if self.relay else None}

    def write_info(self):
        if self.a.info:
            tmp = self.a.info + ".tmp"
            with open(tmp, "w") as f:
                json.dump(self.info(), f, ensure_ascii=False, indent=1)
            os.replace(tmp, self.a.info)

    def fill(self, b):
        space, sub = b.get("space"), b.get("sub")
        db = sqlite3.connect(f"file:{os.path.join(self.data, 'registry.sqlite3')}?mode=ro", uri=True)
        try:
            # The month counts to the space's Apple account (space.py space_state_locked), else to the space.
            find = "SELECT s.id, a.subject FROM spaces s LEFT JOIN space_accounts a ON a.space=s.id WHERE "
            if isinstance(sub, str) and sub:
                salt = bytes.fromhex(db.execute("SELECT value FROM meta WHERE key='account_salt'").fetchone()[0])
                row = db.execute(find + "a.provider='apple' AND a.subject=?",
                                 (hmac.new(salt, sub.encode(), hashlib.sha256).hexdigest(),)).fetchone()
            elif isinstance(space, str) and space:
                row = db.execute(find + "s.id=?", (space,)).fetchone()
            else:
                return 400, {"error": "sub or space"}
        finally:
            db.close()
        if not row:
            return 404, {"error": "no space for that Apple account" if sub else "no such space"}
        space, account = row[0], ("u_" + row[1][:16] if row[1] else row[0])
        if space == self.owner["space"]:
            return 400, {"error": "the owner's space has no limits"}
        month, store = b.get("month"), b.get("store")
        if month is None and store is None:
            month = store = True
        with self.restart:
            self.restarting = True
            try:
                self.stop_relay()  # it writes this month's use on the way out
                path = os.path.join(self.data, "usage.json")
                try:
                    with open(path) as f:
                        usage = json.load(f)
                except (OSError, ValueError):
                    usage = {}
                now = datetime.now(timezone.utc).strftime("%Y-%m")
                counted = usage.get("bytes", {}) if usage.get("month") == now else {}
                if month is not None:
                    counted[account] = max(counted.get(account, 0), self.month_limit) if month else 0
                with open(path, "w") as f:
                    json.dump({"month": now, "bytes": counted}, f)
                filler = os.path.join(self.data, "spaces", space, "projects", FILLER)
                if store:
                    os.makedirs(os.path.dirname(filler), exist_ok=True)
                    with open(filler, "wb") as f:
                        f.truncate(int(self.store_limit))
                elif store is False and os.path.exists(filler):
                    os.remove(filler)
                self.start_relay()
            finally:
                self.restarting = False
            self.write_info()
        return 200, {"space": space, "month": counted.get(account, 0),
                     "store": os.path.getsize(filler) if os.path.exists(filler) else 0}

    def control_handler(local):
        class Handler(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, *a):
                pass

            def send(self, status, body):
                raw = json.dumps(body, ensure_ascii=False).encode()
                self.send_response(status)
                self.send_header("Content-Type", "application/json; charset=utf-8")
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)

            def do_GET(self):
                self.send(*((200, local.info()) if self.path == "/" else (404, {"error": "not found"})))

            def do_POST(self):
                n = int(self.headers.get("Content-Length") or 0)
                try:
                    b = json.loads(self.rfile.read(n)) if 0 < n <= 65536 else {}
                except ValueError:
                    b = None
                if self.path != "/fill":
                    return self.send(404, {"error": "not found"})
                if not isinstance(b, dict):
                    return self.send(400, {"error": "a JSON object"})
                try:
                    self.send(*local.fill(b))
                except Exception as e:  # the relay did not come back: say so, and the main loop stops everything
                    self.send(500, {"error": mask(str(e))[:2000]})
        return Handler

    # ----------------------------------------------------------------

    def run(self):
        self.setup()
        self.start_relay()
        self.open_door()
        self.seed_owner()
        self.write_info()
        i = self.info()
        print("official relay on this machine, ready", flush=True)
        print(f"  relay    {i['relay']}", flush=True)
        print(f"  apple    {i['apple']}   (POST sign, POST subject; signs in as {i['sub']})", flush=True)
        print(f"  control  {i['control']}   (POST fill)", flush=True)
        print(f"  owner    space {self.owner['space']}: {len(self.owner['devices'])} devices, "
              f"{len(self.owner['publishers'])} 发布机, {len(self.owner['projects'])} project", flush=True)
        while not self.stopped.wait(1):
            if not self.restarting and self.relay.poll() is not None:
                print("the relay stopped on its own:\n" + self.relay_log(), flush=True)
                return 1
        return 0

    def close(self):
        self.stopped.set()
        self.stop_relay()
        for srv in self.servers:
            srv.shutdown()
            srv.server_close()
        if self.door:
            self.door.close()
        if self.tmp:
            shutil.rmtree(self.tmp, ignore_errors=True)
        if self.a.info:
            try:
                os.remove(self.a.info)
            except OSError:
                pass


def main():
    ap = argparse.ArgumentParser(description="The official relay on this machine, with Apple played by fake_apple.py.")
    ap.add_argument("--audiences", required=True, help="the App test build's bundle ids, comma separated")
    ap.add_argument("--services-id", required=True, help="the Services ID the Mac's sign-in in the browser uses")
    ap.add_argument("--port", type=int, default=18091, help="the relay; fake Apple +1, control +2; 0 takes free ones")
    ap.add_argument("--lan", nargs="?", const="auto", help="listen on the network too (HOST: the address to give out)")
    ap.add_argument("--sub", default="001234.f4c3a991e0c14cbd9c8e0f8f0a2b3c4d.1217", help="who signs in at Apple at first")
    ap.add_argument("--info", help="write the addresses and the owner's ids here as JSON once ready")
    a = ap.parse_args()
    for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(sig, lambda *_: STOP.set())
    local = Local(a)
    try:
        return local.run()
    finally:
        local.close()


if __name__ == "__main__":
    sys.exit(main())
