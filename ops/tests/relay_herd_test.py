"""One device's heartbeat must not wake every other device's pull/wait (OFFICIAL-RELAY-PLAN「开放前必修」①).

Starts a local relay, has WAITERS devices hold POST space/pull/wait, and compares the relay's CPU per heartbeat with
those waiters against the same heartbeats with nobody waiting. When a heartbeat wakes every waiter the cost grows with
the number of waiters (about 15 ms per beat at 200 on a Mac mini, against 2 ms alone); woken only for itself it stays
flat. Run with <repo root>.
"""
import hashlib
import http.client
import json
import os
import resource
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import uuid
from pathlib import Path

REPO = Path(sys.argv.pop(1)).resolve()
WAITERS = 200
BEATS = 150


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def cpu_seconds(pid):
    if sys.platform.startswith("linux"):
        with open(f"/proc/{pid}/stat") as f:
            fields = f.read().rsplit(")", 1)[1].split()
        return (int(fields[11]) + int(fields[12])) / os.sysconf("SC_CLK_TCK")
    out = subprocess.run(["ps", "-o", "time=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
    total = 0.0
    for part in out.replace("-", ":").split(":"):
        total = total * 60 + float(part)
    return total


class HerdTest(unittest.TestCase):
    def setUp(self):
        soft, hard = resource.getrlimit(resource.RLIMIT_NOFILE)
        want = min(hard if hard != resource.RLIM_INFINITY else 4096, 4096)
        if soft < want:
            resource.setrlimit(resource.RLIMIT_NOFILE, (want, hard))
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        cred = Path(tmp.name) / "cred"
        cred.mkdir()
        self.worker = "wk-" + uuid.uuid4().hex
        (cred / "tokens.json").write_text(json.dumps({
            "worker": hashlib.sha256(self.worker.encode()).hexdigest(),
            "device": hashlib.sha256(uuid.uuid4().hex.encode()).hexdigest(),
        }))
        self.port = free_port()
        env = dict(os.environ, PUBFLOW_RELAY_DATA=str(Path(tmp.name) / "data"), PUBFLOW_RELAY_PORT=str(self.port),
                   CREDENTIALS_DIRECTORY=str(cred), PUBFLOW_JANITOR_S="3600")
        self.server = subprocess.Popen([sys.executable, "-I", str(REPO / "ops/relay/relay.py")], env=env,
                                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        self.addCleanup(self.server.wait)
        self.addCleanup(self.server.terminate)
        for _ in range(100):
            try:
                self.call("GET", "health", self.worker)
                return
            except OSError:
                time.sleep(.05)
        self.fail("test relay did not start")

    def call(self, method, route, token, body=None, conn=None, timeout=10):
        c = conn or http.client.HTTPConnection("127.0.0.1", self.port, timeout=timeout)
        c.request(method, "/api/" + route, body=json.dumps(body).encode() if body is not None else b"{}",
                  headers={"Authorization": "Bearer " + token, "Content-Type": "application/json"})
        r = c.getresponse()
        raw = r.read()
        if conn is None:
            c.close()
        return r.status, raw

    def enroll(self, i):
        st, raw = self.call("POST", "space/enroll", self.worker,
                            {"name": f"Mac {i}", "kind": "macmini", "sharesProjects": True, "deviceKey": f"herd-{i}"})
        self.assertEqual(st, 200)
        return json.loads(raw)["token"]

    def cpu_per_beat(self, token):
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=10)
        before = cpu_seconds(self.server.pid)
        for _ in range(BEATS):
            st, _ = self.call("POST", "space/heartbeat", token, {"name": "Mac 0", "kind": "macmini", "heartbeatSec": 40},
                              conn=conn)
            self.assertEqual(st, 200)
        used = cpu_seconds(self.server.pid) - before
        conn.close()
        return used / BEATS

    def test_heartbeat_wakes_only_its_own_device(self):
        beater = self.enroll(0)
        waiters = [self.enroll(i) for i in range(1, WAITERS + 1)]
        alone = self.cpu_per_beat(beater)

        stop = threading.Event()
        held = threading.Semaphore(0)

        def hold(token):
            conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=70)
            held.release()
            while not stop.is_set():
                try:
                    self.call("POST", "space/pull/wait?timeout=55", token, conn=conn, timeout=70)
                except OSError:
                    if stop.is_set():
                        return
                    conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=70)
            conn.close()

        threads = [threading.Thread(target=hold, args=(t,), daemon=True) for t in waiters]
        for t in threads:
            t.start()
        for _ in threads:
            held.acquire()
        time.sleep(3)  # every waiter is inside pull/wait and the relay is idle again
        crowded = self.cpu_per_beat(beater)
        stop.set()
        print(f"\nCPU per heartbeat: {alone * 1000:.2f} ms alone, {crowded * 1000:.2f} ms with {WAITERS} devices waiting",
              file=sys.stderr)
        # Woken only for itself, a heartbeat costs the same with or without others waiting (1 ms of slack for the timer).
        self.assertLess(crowded, alone * 2 + 0.001,
                        f"a heartbeat costs {crowded * 1000:.1f} ms with {WAITERS} waiting, {alone * 1000:.1f} ms alone")


if __name__ == "__main__":
    unittest.main(verbosity=2)
