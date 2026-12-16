"""Run on a Mac: python3 ops/tests/relay_lan_test.py <repo root>
Set PF_TEST_BONJOUR=1 to also register and resolve a disposable Bonjour instance.
"""
import base64
import hashlib
import hmac
import http.client
import importlib.util
import json
import os
from pathlib import Path
import pty
import re
import runpy
import secrets
import select
import signal
import socket
import ssl
import stat
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest.mock import patch
from urllib.parse import parse_qs, urlsplit

REPO = Path(sys.argv.pop(1)).resolve()
RELAY = REPO / "ops/relay/relay.py"
CERT = REPO / "ops/relay/lan-cert.sh"


def pin_of(der):
    return base64.urlsafe_b64encode(hashlib.sha256(der).digest()).decode().rstrip("=")


def expected_check(code, pin):
    mac = hmac.digest(code.encode(), ("oneflow-pair-check-v1:" + pin).encode(), "sha256")
    return f"{int.from_bytes(mac[:4], 'big') % 10000:04d}"


def stop(proc):
    if proc.poll() is None:
        proc.terminate()
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()
            raise


def read_until(fd, marker, timeout=8):
    buf = b""
    end = time.monotonic() + timeout
    while marker not in buf:
        if not select.select([fd], [], [], max(0, end - time.monotonic()))[0]:
            raise AssertionError("timed out waiting for subprocess output")
        data = os.read(fd, 4096)
        if not data:
            raise AssertionError("subprocess exited early")
        buf += data
    return buf.decode()


class LanTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.tmp = Path(temp.name)
        self.name = "测试-" + secrets.token_hex(6)
        self.worker, self.legacy = (secrets.token_urlsafe(32) for _ in range(2))
        hashes = {role: hashlib.sha256(token.encode()).hexdigest()
                  for role, token in (("worker", self.worker), ("device", self.legacy))}
        (self.tmp / "tokens.json").write_text(json.dumps(hashes))
        data = self.tmp / "data"
        data.mkdir()
        (data / "worker.json").write_text(json.dumps({"name": self.name}))
        self.env = dict(HOME=temp.name, PATH=os.environ["PATH"], CREDENTIALS_DIRECTORY=temp.name,
                        PUBFLOW_RELAY_DATA=str(data))
        with socket.socket() as local, socket.socket() as lan:
            local.bind(("127.0.0.1", 0))
            lan.bind(("127.0.0.1", 0))
            self.port = local.getsockname()[1]
            self.lan_port = lan.getsockname()[1]
        self.env["PUBFLOW_RELAY_PORT"] = str(self.port)

    def make_cert(self):
        directory = self.tmp / "tls"
        self.pin = subprocess.check_output([CERT, directory], text=True, env=self.env).strip()
        self.cert = directory / "lan.crt"
        self.key = directory / "lan.key"

    def start(self, lan=True, bonjour=False):
        if lan:
            self.make_cert()
            self.env.update(PUBFLOW_RELAY_LAN_PORT=str(self.lan_port), PUBFLOW_RELAY_LAN_BIND="127.0.0.1",
                            PUBFLOW_RELAY_LAN_HOST="127.0.0.1", PUBFLOW_RELAY_TLS_CERT=str(self.cert),
                            PUBFLOW_RELAY_TLS_KEY=str(self.key))
        if bonjour:
            self.env["PUBFLOW_RELAY_BONJOUR"] = "1"
            del self.env["PUBFLOW_RELAY_LAN_HOST"]  # Exercise the Mac hostname default.
        self.proc = subprocess.Popen([sys.executable, RELAY], env=self.env, stdout=subprocess.DEVNULL)
        self.addCleanup(stop, self.proc)
        end = time.monotonic() + 5
        while time.monotonic() < end:
            self.assertIsNone(self.proc.poll(), "relay failed to start")
            try:
                self.req("GET", "health", local=True)
                return
            except ConnectionRefusedError:
                time.sleep(.03)
        self.fail("relay startup timed out")

    def req(self, method, path, token=None, body=None, *, local=False, expected=200, pin=None, ip=None):
        if local:
            conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=3)
        else:
            context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
            context.check_hostname = False
            context.verify_mode = ssl.CERT_NONE
            context.minimum_version = context.maximum_version = ssl.TLSVersion.TLSv1_2
            conn = http.client.HTTPSConnection("127.0.0.1", self.lan_port, context=context, timeout=3)
        try:
            if not local:
                conn.connect()
                if not hmac.compare_digest(pin_of(conn.sock.getpeercert(binary_form=True)), pin or self.pin):
                    raise ssl.CertificateError("certificate pin mismatch")
            headers = {}
            if token:
                headers["Authorization"] = "Bearer " + token
            if ip:
                headers["CF-Connecting-IP"] = ip
            if isinstance(body, dict):
                body = json.dumps(body).encode()
                headers["Content-Type"] = "application/json"
            conn.request(method, "/api/" + path, body, headers)
            response = conn.getresponse()
            self.assertEqual(response.status, expected, f"{method} {path}")
            return json.loads(response.read())
        finally:
            conn.close()

    def test_certificate(self):
        self.make_cert()
        description = subprocess.check_output(["/usr/bin/openssl", "x509", "-in", self.cert, "-noout", "-text"],
                                              text=True)
        host = subprocess.check_output(["/usr/sbin/scutil", "--get", "LocalHostName"], text=True).strip()
        for field in ("ASN1 OID: prime256v1", "Version: 3", "Signature Algorithm: ecdsa-with-SHA256",
                      "CA:FALSE", "Digital Signature", "TLS Web Server Authentication", f"DNS:{host}.local"):
            self.assertIn(field, description)
        self.assertRegex(self.pin, r"^[A-Za-z0-9_-]{43}$")
        self.assertEqual(self.pin, pin_of(ssl.PEM_cert_to_DER_cert(self.cert.read_text())))
        for path, mode in ((self.key, 0o600), (self.key.parent, 0o700)):
            self.assertEqual(stat.S_IMODE(path.stat().st_mode), mode)
        before = (self.key.read_bytes(), self.cert.read_bytes())
        retry = subprocess.run([CERT, self.key.parent], env=self.env, capture_output=True)
        self.assertNotEqual(retry.returncode, 0)
        self.assertEqual(before, (self.key.read_bytes(), self.cert.read_bytes()))

    def test_handshake(self):
        self.start()
        old_tls = subprocess.run(["/usr/bin/openssl", "s_client", "-tls1_1", "-connect",
                                  f"127.0.0.1:{self.lan_port}"], input=b"", capture_output=True, timeout=3)
        self.assertNotEqual(old_tls.returncode, 0)
        self.assertIn(b"alert protocol version", old_tls.stderr)
        with socket.create_connection(("127.0.0.1", self.lan_port)) as stalled:
            self.assertEqual(self.req("GET", "health"), {"ok": True})
            with self.assertRaisesRegex(ssl.CertificateError, "pin mismatch"):
                self.req("GET", "health", pin="A" * 43)
            stalled.settimeout(12)
            self.assertEqual(stalled.recv(1), b"")

    def test_access(self):
        self.start()
        owner = self.req("GET", "me", self.legacy)["publisher"]
        other = self.req("POST", "publishers", self.worker, {"name": "第二台"}, local=True)
        for token, pub in ((self.worker, owner), (other["token"], other["publisher"])):
            self.assertEqual(self.req("GET", "lan", token, local=True), {
                "url": f"https://127.0.0.1:{self.lan_port}/api/", "pin": self.pin,
                "publisher": pub["id"], "name": pub["name"]})
            for method, path in (("GET", "health"), ("GET", "worker"), ("POST", "pairings/claim"),
                                 ("POST", "pairings/any/result"), ("POST", "worker/claim")):
                self.assertEqual(self.req(method, path, token, expected=403), {"error": "forbidden"})
        for token in (None, self.legacy, self.worker):
            self.req("GET", "lan", token, expected=403)
            for method, path in (("POST", "install"), ("GET", "install/" + "a" * 32 + "/app.ipa")):
                self.req(method, path, token, expected=404)
        self.req("GET", "lan", local=True, expected=401)
        self.req("GET", "lan", self.legacy, local=True, expected=403)
        self.req("GET", "worker", expected=401)

    def test_claim_and_submit(self):
        self.start()
        for local in (False, True):
            issued = self.req("POST", "pairings", self.worker, local=True)
            code = issued["code"]
            claimed = self.req("POST", "pairings/claim", body={"code": (code[:4] + "- " + code[4:]).lower()},
                               local=local)
            pairing = "pairings/" + issued["id"]
            self.assertEqual(claimed["check"], expected_check(code, self.pin))
            self.assertEqual(self.req("GET", pairing, self.worker, local=True)["check"], claimed["check"])
            self.req("POST", pairing + "/approve", self.worker, local=True)
            phone = self.req("POST", pairing + "/result", body={"poll": claimed["poll"]})["token"]
            self.assertTrue(phone.startswith("pfd_"))
        for token in (phone, self.legacy):
            jid = secrets.token_hex(8)
            path = "jobs/" + jid
            self.req("PUT", path + "/files/01.jpg", token, b"\xff\xd8test")
            self.req("POST", path, token, {"id": jid, "images": ["01.jpg"], "platforms": {"xhs": {
                "mode": "images", "count": 1}}, "confirm": True, "dry": True})
            self.assertEqual(self.req("GET", path, token)["state"], "queued")

    def test_source_limit(self):
        self.start()
        for i in range(6):
            self.req("POST", "pairings/claim", body={"code": "invalid"}, ip=f"192.0.2.{i+1}",
                     expected=404 if i < 5 else 429)

    def test_without_lan_and_known_vector(self):
        self.start(lan=False)
        self.req("GET", "lan", self.worker, local=True, expected=404)
        with patch.dict(os.environ, self.env, clear=True):
            relay = runpy.run_path(str(RELAY))
        pin = "h43xdDqnZxekTJ_0hiZIn5lHhjaEl95qIT8liUmiI6U"
        self.assertEqual(relay["pairing_check"]("K7M9P4X2", pin), "8908")
        code = self.req("POST", "pairings", self.worker, local=True)["code"]
        self.assertRegex(self.req("POST", "pairings/claim", body={"code": code}, local=True)["check"], r"^\d{4}$")
        stop(self.proc)
        # Exercise Registry.claim with fixed RNG draws; real random numbers can coincide.
        registry = relay["Registry"]()
        self.addCleanup(registry.db.close)
        with registry.db, patch.object(secrets, "randbelow", side_effect=[7, 8100]):
            for expected in ("0007", "8100"):
                issued = registry.issue(registry.owner)
                status, claim = registry.claim({"code": issued["code"]}, "192.0.2.1")
                self.assertEqual((status, claim["check"]), (200, expected))

    def test_certificate_without_listener(self):
        self.make_cert()
        other_dir = self.tmp / "other"
        other = subprocess.check_output([CERT, other_dir], text=True, env=self.env).strip()
        self.assertNotEqual(self.pin, other)
        with self.cert.open("ab") as chain:
            chain.write((other_dir / "lan.crt").read_bytes())
        self.env["PUBFLOW_RELAY_TLS_CERT"] = str(self.cert)
        self.start(lan=False)
        self.req("GET", "lan", self.worker, local=True, expected=404)
        code = self.req("POST", "pairings", self.worker, local=True)["code"]
        check = self.req("POST", "pairings/claim", body={"code": code}, local=True)["check"]
        self.assertEqual(check, expected_check(code, self.pin))

    def test_requires_tls_files(self):
        self.make_cert()
        for missing in ("PUBFLOW_RELAY_TLS_KEY", "PUBFLOW_RELAY_TLS_CERT"):
            env = dict(self.env, PUBFLOW_RELAY_LAN_PORT=str(self.lan_port), PUBFLOW_RELAY_TLS_KEY=str(self.key),
                       PUBFLOW_RELAY_TLS_CERT=str(self.cert))
            del env[missing]
            result = subprocess.run([sys.executable, RELAY], env=env, capture_output=True, timeout=4)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(missing.encode(), result.stderr)

    def test_pair_link(self):
        self.start()
        tf = self.tmp / "worker.token"
        tf.write_text(self.worker)
        env = dict(self.env, PUBFLOW_RELAY=f"http://127.0.0.1:{self.port}/api/",
                   PUBFLOW_TOKEN_FILE=str(tf), PUBFLOW_PAIR_GUI="0")
        proc = subprocess.Popen(["node", REPO / "ops/mac-publisher/pair.mjs"], env=env, stdin=subprocess.PIPE,
                                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        self.addCleanup(proc.stdin.close)
        self.addCleanup(proc.stdout.close)
        self.addCleanup(stop, proc)
        out = read_until(proc.stdout.fileno(), "手机和这台 Mac 需要连接同一 Wi-Fi 网络".encode())
        link = re.search(r"oneflow://pair\?\S+", out)[0]
        code = re.search(r"配对码 (\w{4})-(\w{4})", out)
        self.assertEqual(parse_qs(urlsplit(link).query), {
            "c": [code[1] + code[2]], "k": [self.pin], "r": [f"https://127.0.0.1:{self.lan_port}/api/"]})

        claim = self.req("POST", "pairings/claim", body={"code": code[1] + code[2]})
        read_until(proc.stdout.fileno(), claim["check"].encode())
        proc.stdin.write(b"n\n")
        proc.stdin.flush()
        self.assertEqual(proc.wait(timeout=5), 0)
        result = self.req("POST", f"pairings/{claim['id']}/result", body={"poll": claim["poll"]})
        self.assertEqual(result["state"], "denied")

    def test_code_commits_to_certificate(self):
        self.start()
        with patch.dict(os.environ, self.env, clear=True):
            relay = runpy.run_path(str(RELAY))
        commit = relay["code_commitment"]
        self.assertEqual(commit("K7M9", "h43xdDqnZxekTJ_0hiZIn5lHhjaEl95qIT8liUmiI6U"), "5AEZ")
        self.assertEqual(relay["pairing_check"]("K7M95AEZ", "h43xdDqnZxekTJ_0hiZIn5lHhjaEl95qIT8liUmiI6U"), "9720")
        for _ in range(5):
            code = self.req("POST", "pairings", self.worker, local=True)["code"]
            self.assertRegex(code, r"^[23456789ABCDEFGHJKMNPQRSTUVWXYZ]{8}$")
            self.assertEqual(code[4:], commit(code[:4], self.pin), code)

    def held(self, n):
        """n connections to the entry on the network that never begin their handshake, once the relay holds them."""
        socks = [socket.create_connection(("127.0.0.1", self.lan_port)) for _ in range(n)]
        for s in socks:
            self.addCleanup(s.close)
        time.sleep(.5)
        return socks

    def test_lan_connections_bounded(self):
        # Full: one more is turned away at once, the 127.0.0.1 entry (heartbeats, claims) goes on, and a place let go
        # is taken again.
        self.env.update(PUBFLOW_RELAY_LAN_MAX="2", PUBFLOW_RELAY_LAN_MAX_PER_SOURCE="8")
        self.start()
        socks = self.held(2)
        with self.assertRaises(OSError):
            self.req("GET", "health")
        self.assertEqual(self.req("GET", "health", local=True), {"ok": True})
        for s in socks:
            s.close()
        time.sleep(.5)
        self.assertEqual(self.req("GET", "health"), {"ok": True})

    def test_lan_connections_bounded_per_source(self):
        self.env.update(PUBFLOW_RELAY_LAN_MAX="8", PUBFLOW_RELAY_LAN_MAX_PER_SOURCE="2")
        self.start()
        socks = self.held(2)
        with self.assertRaises(OSError):
            self.req("GET", "health")
        for s in socks:
            s.close()
        time.sleep(.5)
        self.assertEqual(self.req("GET", "health"), {"ok": True})

    def tls_to_lan(self):
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        context.check_hostname = False
        context.verify_mode = ssl.CERT_NONE
        tls = context.wrap_socket(socket.create_connection(("127.0.0.1", self.lan_port), timeout=10))
        self.addCleanup(tls.close)
        return tls

    def test_headers_in_time(self):
        # Headers sent a byte now and then: cut once their time is up, however steadily they trickle.
        self.env["PUBFLOW_RELAY_LAN_HEADERS_S"] = "2"
        self.start()
        tls = self.tls_to_lan()
        tls.sendall(b"GET /api/health HTTP/1.1\r\nHost: 127.0.0.1\r\n")
        started = time.monotonic()
        closed = False
        while time.monotonic() - started < 6 and not closed:
            try:
                tls.sendall(b"X")
                if select.select([tls], [], [], .4)[0]:
                    closed = tls.recv(1) == b""
            except (OSError, ssl.SSLError):
                closed = True
        self.assertTrue(closed, "a request whose headers never end held its connection")
        self.assertLess(time.monotonic() - started, 4.5)
        self.assertEqual(self.req("GET", "health"), {"ok": True})

    def test_pairing_body_in_time(self):
        self.env.update(PUBFLOW_RELAY_LAN_HEADERS_S="2", PUBFLOW_RELAY_LAN_MAX="1")
        self.start()
        tls = self.tls_to_lan()
        tls.sendall(b"POST /api/pairings/claim HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\n"
                    b"Content-Length: 200\r\n\r\n")
        started = time.monotonic()
        closed = False
        while time.monotonic() - started < 6 and not closed:
            try:
                tls.sendall(b" ")
                if select.select([tls], [], [], .4)[0]:
                    closed = tls.recv(1) == b""
            except (OSError, ssl.SSLError):
                closed = True
        self.assertTrue(closed, "a pairing call sending its body slowly held its place")
        self.assertLess(time.monotonic() - started, 4.5)
        time.sleep(.6)
        # The only place (LAN_MAX=1) is free again without the client letting go first.
        self.assertEqual(self.req("GET", "health"), {"ok": True})

    def test_pairing_answer_not_cut_once_its_body_is_in(self):
        self.make_cert()
        self.env.update(PUBFLOW_RELAY_LAN_PORT=str(self.lan_port), PUBFLOW_RELAY_LAN_BIND="127.0.0.1",
                        PUBFLOW_RELAY_LAN_HOST="127.0.0.1", PUBFLOW_RELAY_TLS_CERT=str(self.cert),
                        PUBFLOW_RELAY_TLS_KEY=str(self.key), PUBFLOW_RELAY_LAN_HEADERS_S="1")
        with patch.dict(os.environ, self.env, clear=True):
            spec = importlib.util.spec_from_file_location("relay_under_test", RELAY)
            relay = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(relay)
        relay.HASHES = json.loads((self.tmp / "tokens.json").read_text())
        relay.registry = relay.Registry(relay.certificate_pin(str(self.cert)))
        self.addCleanup(relay.registry.db.close)
        local = relay.ThreadingHTTPServer(("127.0.0.1", self.port), relay.Handler)
        local.lan_url = None
        lan = relay.LanServer(self.lan_port, str(self.cert), str(self.key))
        for server in (local, lan):
            threading.Thread(target=server.serve_forever, daemon=True).start()
            self.addCleanup(server.server_close)
            self.addCleanup(server.shutdown)
        slow_result = relay.Registry.result

        def result(registry, pid, poll):
            time.sleep(2)
            return slow_result(registry, pid, poll)

        relay.Registry.result = result
        issued = self.req("POST", "pairings", self.worker, local=True)
        claimed = self.req("POST", "pairings/claim", body={"code": issued["code"]})
        self.req("POST", "pairings/%s/approve" % issued["id"], self.worker, local=True)
        answer = self.req("POST", "pairings/%s/result" % issued["id"], body={"poll": claimed["poll"]})
        self.assertEqual(answer["state"], "approved")
        self.assertTrue(answer["token"].startswith("pfd_"))

    def test_slow_upload_is_not_cut(self):
        # Past the time for headers, a body that keeps coming is taken whole.
        self.env["PUBFLOW_RELAY_LAN_HEADERS_S"] = "1"
        self.start()
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        context.check_hostname = False
        context.verify_mode = ssl.CERT_NONE
        conn = http.client.HTTPSConnection("127.0.0.1", self.lan_port, context=context, timeout=10)
        self.addCleanup(conn.close)
        body = b"\xff\xd8" + b"x" * 3998
        conn.putrequest("PUT", "/api/jobs/%s/files/01.jpg" % secrets.token_hex(8))
        conn.putheader("Authorization", "Bearer " + self.legacy)
        conn.putheader("Content-Type", "image/jpeg")
        conn.putheader("Content-Length", str(len(body)))
        conn.endheaders()
        for i in range(0, len(body), 1000):
            conn.send(body[i:i + 1000])
            time.sleep(.8)
        self.assertEqual(conn.getresponse().status, 200)

    @unittest.skipUnless(os.environ.get("PF_TEST_BONJOUR") == "1", "set PF_TEST_BONJOUR=1 to advertise")
    def test_bonjour(self):
        self.start(bonjour=True)
        pub = self.req("GET", "lan", self.worker, local=True)["publisher"]
        # dns-sd is interactive. A pty makes its TXT output available before it exits.
        master, slave = pty.openpty()
        self.addCleanup(os.close, master)
        try:
            lookup = subprocess.Popen(["/usr/bin/dns-sd", "-L", self.name, "_oneflow._tcp", "local"],
                                      stdout=slave, stderr=slave)
        finally:
            os.close(slave)
        self.addCleanup(stop, lookup)
        output = read_until(master, ("pin=" + self.pin).encode(), 15)
        host = subprocess.check_output(["/usr/sbin/scutil", "--get", "LocalHostName"], text=True).strip()
        for item in ("v=1", "pub=" + pub, "host=" + host + ".local", "port=" + str(self.lan_port)):
            self.assertIn(item, output)

        def registrar():
            pids = subprocess.check_output(["pgrep", "-P", str(self.proc.pid), "-x", "dns-sd"], text=True)
            return int(pids.strip())

        child = registrar()
        os.kill(child, signal.SIGTERM)
        end = time.monotonic() + 9
        while time.monotonic() < end:
            try:
                replacement = registrar()
                if replacement != child:
                    break
            except subprocess.CalledProcessError:
                pass
            time.sleep(.2)
        else:
            self.fail("Bonjour registration was not restarted")
        stop(self.proc)
        with self.assertRaises(ProcessLookupError):
            os.kill(replacement, 0)

    @unittest.skipUnless(os.environ.get("PF_TEST_BONJOUR") == "1", "set PF_TEST_BONJOUR=1 to advertise")
    def test_bonjour_left_by_a_killed_relay(self):
        self.start(bonjour=True)
        end = time.monotonic() + 5
        while time.monotonic() < end:
            try:
                orphan = int(subprocess.check_output(["pgrep", "-P", str(self.proc.pid), "-x", "dns-sd"], text=True))
                break
            except subprocess.CalledProcessError:
                time.sleep(.2)
        else:
            self.fail("no dns-sd started")
        self.addCleanup(lambda: subprocess.run(["kill", str(orphan)], capture_output=True))
        # Killed once the relay has written down which dns-sd is its own.
        pid_file = Path(self.env["PUBFLOW_RELAY_DATA"]) / "bonjour.pid"
        end = time.monotonic() + 5
        while not pid_file.exists() and time.monotonic() < end:
            time.sleep(.1)
        self.assertEqual(json.loads(pid_file.read_text()), orphan)
        os.kill(self.proc.pid, signal.SIGKILL)
        self.proc.wait()
        time.sleep(.5)
        os.kill(orphan, 0)  # still there, saying the relay is here
        again = subprocess.Popen([sys.executable, RELAY], env=self.env, stdout=subprocess.DEVNULL)
        self.addCleanup(stop, again)
        end = time.monotonic() + 8
        while time.monotonic() < end:
            try:
                os.kill(orphan, 0)
            except ProcessLookupError:
                break
            time.sleep(.2)
        else:
            self.fail("the dns-sd left behind was not stopped")


if __name__ == "__main__":
    unittest.main(verbosity=2)
