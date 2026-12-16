"""Local integration tests for pairing, tenant isolation and pair.mjs. Run with <repo root>."""
import base64
import concurrent.futures
import hashlib
import http.client
import json
import os
from pathlib import Path
import queue
import re
import secrets
import sqlite3
import stat
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import uuid
from datetime import datetime, timezone

REPO = Path(sys.argv.pop(1)).resolve()
PORT = 18096
JPEG = b"\xff\xd8test"
MANIFEST = {"confirm": True, "images": ["01.jpg"], "platforms": {"xhs": {}, "dy": {}}}
OFFLINE = "发布机连不上，等了 30 分钟没发出去，可以重发"


def change_json(path, **changes):
    st = json.loads(path.read_text())
    st.update(changes)
    tmp = path.with_suffix(".fixture")
    tmp.write_text(json.dumps(st))
    tmp.replace(path)


def iso_ago(seconds):
    return datetime.fromtimestamp(time.time() - seconds, timezone.utc).isoformat()


# 16px solid images, for the binary HTTP responses and the browser fixture.
IMAGES = json.loads((REPO / "ops/tests/fixtures/account-images.json").read_text())
AVATAR, PICS = IMAGES["jpeg"], IMAGES["png"]


class RelayTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.tmp = Path(temp.name)
        self.data = self.tmp / "data"
        self.db = self.data / "registry.sqlite3"
        cred = self.tmp / "cred"
        cred.mkdir()
        self.legacy, self.worker = (secrets.token_urlsafe(32) for _ in range(2))
        hashes = {role: hashlib.sha256(token.encode()).hexdigest()
                  for role, token in (("device", self.legacy), ("worker", self.worker))}
        (cred / "tokens.json").write_text(json.dumps(hashes))
        self.env = dict(os.environ, PUBFLOW_RELAY_PORT=str(PORT), CREDENTIALS_DIRECTORY=str(cred),
                        PUBFLOW_RELAY_DATA=str(self.data), PUBFLOW_JANITOR_S="120")
        self.log = (self.tmp / "relay.log").open("w+")
        self.addCleanup(self.log.close)
        self.secrets = [self.legacy, self.worker]
        self.credentials = self.secrets.copy()
        self.ip_count = 0
        self.server = None
        self.addCleanup(self.stop)
        self.start()

    def start(self):
        self.server = subprocess.Popen([sys.executable, REPO / "ops/relay/relay.py"], env=self.env,
                                       stdout=self.log, stderr=self.log)
        for _ in range(100):
            self.assertIsNone(self.server.poll(), "test relay failed to start")
            try:
                self.req("GET", "health")
                return
            except ConnectionError:
                time.sleep(.03)
        self.fail("test relay startup timed out")

    def stop(self):
        if self.server and self.server.poll() is None:
            self.server.terminate()
            self.server.wait(timeout=5)

    def sql(self, query, *args):
        db = sqlite3.connect(self.db)
        try:
            with db:
                return db.execute(query, args).fetchall()
        finally:
            db.close()

    def call(self, method, route, token=None, body=None, ip=None):
        conn = http.client.HTTPConnection("127.0.0.1", PORT, timeout=4)
        headers = {}
        if token:
            headers["Authorization"] = "Bearer " + token
        if ip:
            headers["CF-Connecting-IP"] = ip
        if body is not None and not isinstance(body, bytes):
            body = json.dumps(body).encode()
            headers["Content-Type"] = "application/json"
        try:
            conn.request(method, "/api/" + route, body, headers)
            r = conn.getresponse()
            raw = r.read()
            if r.status == 200 and method == "GET" and (route.startswith("worker/avatar/") or route.endswith("/qr")):
                self.assertEqual(r.getheader("Content-Type"), "image/png" if route.endswith("/qr") else "image/jpeg")
                self.assertEqual(r.getheader("Cache-Control"), "no-store")
            obj = json.loads(raw) if raw and r.getheader("Content-Type") == "application/json" else raw
            if isinstance(obj, dict):
                for key in ("token", "poll", "code"):
                    if obj.get(key):
                        self.secrets.append(obj[key])
                        if key != "code":
                            self.credentials.append(obj[key])
            return r.status, obj
        finally:
            conn.close()

    def req(self, method, route, token=None, body=None, expected=200, ip=None):
        status, obj = self.call(method, route, token, body, ip)
        # A failed assertion must not include a response body or credential.
        self.assertEqual(status, expected, f"{method} {route}")
        return obj

    def tearDown(self):
        self.log.flush()
        contents = [p.read_bytes() for p in self.data.rglob("*") if p.is_file()]
        contents.append((self.tmp / "relay.log").read_bytes())
        self.assertFalse(any(secret.encode() in blob for secret in self.secrets for blob in contents),
                         "plaintext credential or pairing secret in relay storage or log")

    def job(self, device=None, **fields):
        token = device or self.legacy
        jid = uuid.uuid4().hex
        self.req("PUT", f"jobs/{jid}/files/01.jpg", token, JPEG)
        self.req("POST", f"jobs/{jid}", token, dict(MANIFEST, **fields))
        return jid

    def issue(self, wk=None):
        obj = self.req("POST", "pairings", wk or self.worker)
        self.assertRegex(obj["id"], "^pr_[a-f0-9]{16}$")
        self.assertTrue(re.fullmatch("[23456789ABCDEFGHJKMNPQRSTUVWXYZ]{8}", obj["code"]) is not None)
        self.assertAlmostEqual(obj["expires"], time.time() + 600, delta=2)
        return obj

    def claim(self, code, **phone):
        self.ip_count += 1
        return self.req("POST", "pairings/claim", body={"code": code, "phone": phone}, ip=f"203.0.113.{self.ip_count}")

    def result(self, claim, **kwargs):
        return self.req("POST", f"pairings/{claim['id']}/result", body={"poll": claim["poll"]}, **kwargs)

    def upgrade(self):
        return self.req("POST", "devices/upgrade", self.legacy, {"phone": {"name": "iPad", "model": "Air"}})

    def test_legacy_and_bootstrap(self):
        for token in (None, "incorrect"):
            self.assertEqual(self.req("GET", "me", token, expected=401), {"error": "unauthorized"})
        self.assertEqual(stat.S_IMODE(self.db.stat().st_mode), 0o600)
        me = self.req("GET", "me", self.legacy)
        self.assertEqual(me["device"]["kind"], "legacy")
        pid = me["publisher"]["id"]
        self.assertRegex(pid, "^p_[0-9a-f]{16}$")
        devices = self.req("GET", "devices", self.worker)
        self.assertEqual([d["id"] for d in devices], ["legacy"])
        self.assertTrue(devices[0]["lastUsed"])
        self.req("DELETE", "me", self.legacy, expected=400)
        self.req("DELETE", "devices/legacy", self.worker, expected=400)
        never = self.req("GET", "worker", self.legacy)
        self.assertFalse(never["online"])
        self.assertIsNone(never["lastSeen"])
        self.req("POST", "worker/heartbeat", self.worker, {"name": "Mini", "logins": {"dy": False}})
        self.assertEqual(self.req("GET", "worker", self.legacy)["logins"], {"dy": False})
        j = self.job()
        self.assertEqual(self.req("POST", "worker/claim", self.worker)["id"], j)
        self.assertEqual(self.req("GET", f"jobs/{j}/files/01.jpg", self.worker), JPEG)
        for platform in MANIFEST["platforms"]:
            self.req("POST", f"jobs/{j}/status", self.worker, {"platform": platform, "state": "done"})
        st = self.req("GET", f"jobs/{j}", self.legacy)
        self.assertEqual((st["state"], st["by"]), ("done", "legacy"))
        self.req("POST", "install", self.worker, b"test ipa")
        # Replacing the bootstrap worker hash keeps the same publisher and its data.
        self.stop()
        new_worker = secrets.token_urlsafe(32)
        self.secrets.append(new_worker)
        change_json(self.tmp / "cred/tokens.json", worker=hashlib.sha256(new_worker.encode()).hexdigest())
        self.start()
        self.req("GET", "devices", self.worker, expected=401)
        self.assertEqual(self.req("GET", "me", self.legacy)["publisher"], {"id": pid, "name": "Mini"})
        self.assertEqual(self.req("GET", f"jobs/{j}", new_worker)["state"], "done")

    def test_video_parts_resume_and_complete(self):
        dev = self.upgrade()["token"]
        capability = self.req("GET", "worker", dev)["upload"]
        self.assertEqual(capability, {"partBytes": 33554432, "maxPart": 67108864, "maxVideo": 4294967296, "anyFile": True})
        jid = uuid.uuid4().hex
        job = f"jobs/{jid}"
        video = job + "/files/video.mp4"
        parts = video + "/parts"
        source = b"\x00\x00\x00\x18ftypmp42abcd"
        chunks = [source[:7], source[7:14], source[14:]]
        self.assertEqual(self.req("GET", parts, dev), {"parts": []})
        for i, chunk in [(2, chunks[2]), (0, b"stale"), (0, chunks[0]), (0, chunks[0])]:
            self.assertEqual(self.req("PUT", f"{parts}/{i}", dev, chunk), {"ok": True, "bytes": len(chunk)})
        self.stop()
        self.start()
        self.assertEqual(self.req("GET", parts, dev), {"parts": [
            {"n": i, "bytes": len(chunks[i])} for i in (0, 2)]})
        complete = {"parts": 3, "bytes": len(source)}
        self.assertEqual(self.req("POST", video + "/complete", dev, complete, expected=409),
                         {"error": "missing part 1"})
        self.req("GET", video, self.worker, expected=404)
        self.req("PUT", parts + "/1", dev, chunks[1])
        self.req("POST", video + "/complete", dev, dict(complete, bytes=len(source) - 1), expected=400)
        self.assertEqual(self.req("POST", video + "/complete", dev, complete), {"ok": True, "bytes": len(source)})
        self.assertFalse((self.data / job / "parts").exists())
        self.assertEqual(self.req("GET", parts, dev), {"parts": []})
        self.req("POST", job, dev, {"confirm": True, "platforms": {"dy": {"mode": "video"}}})
        self.req("PUT", parts + "/1", dev, chunks[1], expected=409)
        self.assertEqual(self.req("POST", "worker/claim", self.worker)["id"], jid)
        self.assertEqual(self.req("GET", video, self.worker), source)

    def test_any_file_parts_resume_and_complete(self):
        dev = self.upgrade()["token"]
        jid = uuid.uuid4().hex
        job = f"jobs/{jid}"
        # Large photo (01.jpg) and Live Photo video (01.mov) chunked independently
        jpg_src = JPEG + b"0123456789abcdef" * 8
        jpg_chunks = [jpg_src[:50], jpg_src[50:100], jpg_src[100:]]
        mov_src = b"\x00\x00\x00\x14ftypqt  abcdefghij"
        mov_chunks = [mov_src[:10], mov_src[10:]]
        jpg_base = f"{job}/files/01.jpg"
        mov_base = f"{job}/files/01.mov"
        self.assertEqual(self.req("GET", jpg_base + "/parts", dev), {"parts": []})
        self.req("PUT", jpg_base + "/parts/0", dev, jpg_chunks[0])
        self.req("PUT", jpg_base + "/parts/2", dev, jpg_chunks[2])
        self.req("PUT", mov_base + "/parts/1", dev, mov_chunks[1])
        # Parts live in isolated per-file directories without colliding
        self.assertEqual(self.req("GET", jpg_base + "/parts", dev), {"parts": [
            {"n": 0, "bytes": len(jpg_chunks[0])}, {"n": 2, "bytes": len(jpg_chunks[2])}]})
        self.assertEqual(self.req("GET", mov_base + "/parts", dev), {"parts": [
            {"n": 1, "bytes": len(mov_chunks[1])}]})
        self.req("PUT", jpg_base + "/parts/1", dev, jpg_chunks[1])
        self.req("PUT", mov_base + "/parts/0", dev, mov_chunks[0])
        self.assertEqual(self.req("POST", jpg_base + "/complete", dev, {"parts": 3, "bytes": len(jpg_src)}),
                         {"ok": True, "bytes": len(jpg_src)})
        self.assertEqual(self.req("POST", mov_base + "/complete", dev, {"parts": 2, "bytes": len(mov_src)}),
                         {"ok": True, "bytes": len(mov_src)})
        self.assertFalse((self.data / job / "parts-01.jpg").exists())
        self.assertFalse((self.data / job / "parts-01.mov").exists())
        self.req("POST", job, dev, {"confirm": True, "images": ["01.jpg"],
                                    "platforms": {"xhs": {"mode": "live", "count": 1, "live": ["01.mov"]}}})
        self.assertEqual(self.req("POST", "worker/claim", self.worker)["id"], jid)
        self.assertEqual(self.req("GET", jpg_base, self.worker), jpg_src)
        self.assertEqual(self.req("GET", mov_base, self.worker), mov_src)

        # Header & size validation for non-video chunked files + cleanup on cancel
        bad_job = f"jobs/{uuid.uuid4().hex}"
        self.req("PUT", bad_job + "/files/01.jpg/parts/0", dev, b"not a jpeg header")
        self.req("POST", bad_job + "/files/01.jpg/complete", dev, {"parts": 1, "bytes": 17}, expected=400)
        self.req("POST", bad_job + "/files/01.jpg/complete", dev, {"parts": 1, "bytes": (30 << 20) + 1}, expected=400)
        self.req("PUT", bad_job + "/files/01.mov/parts/0", dev, b"not a mov header!")
        self.req("POST", bad_job + "/files/01.mov/complete", dev, {"parts": 1, "bytes": 17}, expected=400)
        self.req("POST", bad_job + "/files/01.mov/complete", dev, {"parts": 1, "bytes": (40 << 20) + 1}, expected=400)
        self.assertTrue((self.data / bad_job / "parts-01.jpg").is_dir())
        self.assertTrue((self.data / bad_job / "parts-01.mov").is_dir())
        self.req("DELETE", bad_job, dev)
        self.assertFalse((self.data / bad_job / "parts-01.jpg").exists())
        self.assertFalse((self.data / bad_job / "parts-01.mov").exists())

    def test_bili_manifests_and_claim(self):
        job = "jobs/" + uuid.uuid4().hex
        dev = self.legacy
        self.req("PUT", job + "/files/video.mp4", dev, b"\x00\x00\x00\x18ftypmp42abcd")
        spec = {"mode": "video", "video": "video.mp4", "cover": "cover.jpg"}
        draft = {"confirm": True, "title": "标题", "body": "正文", "tags": ["话题"], "platforms": {"bili": spec}}
        self.req("POST", job, dev, draft, expected=400)
        self.req("PUT", job + "/files/cover.jpg", dev, JPEG)
        self.req("POST", job, dev, draft)
        for can in (["cover"], ["bili"]):
            self.req("POST", "worker/claim", self.worker, {"can": can}, expected=204)
        got = self.req("POST", "worker/claim", self.worker, {"can": ["cover", "bili"]})
        for field in ("platforms", "title", "body", "tags"):
            self.assertEqual(got[field], draft[field])

        job = "jobs/" + uuid.uuid4().hex
        images = [f"{i:02}.jpg" for i in range(1, 11)]
        for name in images:
            self.req("PUT", job + "/files/" + name, dev, JPEG)
        draft = {"confirm": True, "platforms": {"bili": {"mode": "images"}}, "images": images}
        self.req("POST", job, dev, draft)
        self.req("POST", "worker/claim", self.worker, expected=204)
        got = self.req("POST", "worker/claim", self.worker, {"can": ["bili"]})
        self.assertEqual(got["platforms"], {"bili": {"mode": "images", "count": 9}})
        self.assertEqual(got["images"], images)

    def test_text_only_article_uses_existing_submit_and_claim(self):
        self.req("POST", "publishers", self.worker, {"name": "Second publisher"})
        route = "jobs/" + uuid.uuid4().hex
        article = {"title": "纯文字文章", "summary": "", "cover": None,
                   "blocks": [{"kind": "text", "text": "没有封面和照片的正文。"}]}
        manifest = {"confirm": True, "dry": True, "images": [], "article": article,
                    "platforms": {"x": {"mode": "article"}}}
        self.assertEqual(self.req("POST", route, self.legacy, manifest)["state"], "queued")
        self.assertTrue(self.req("POST", route, self.legacy, manifest)["again"])
        claimed = self.req("POST", "worker/claim", self.worker)
        for field in ("images", "article", "platforms", "dry"):
            self.assertEqual(claimed[field], manifest[field])
        self.req("POST", route + "/status", self.worker, {"platform": "x", "state": "done"})
        self.assertEqual(self.req("GET", route, self.legacy)["state"], "done")
        invalid = "jobs/" + uuid.uuid4().hex
        self.req("POST", invalid, self.legacy, dict(manifest, article=dict(article, cover="01.jpg")), expected=400)
        self.req("GET", invalid, self.legacy, expected=404)

    def test_video_parts_limits_and_legacy_upload(self):
        dev = self.legacy
        base = f"jobs/{uuid.uuid4().hex}/files/"
        video = base + "video.mp4"
        self.req("PUT", base + "bad.mov/parts/0", dev, b"x", expected=404)
        self.req("GET", base + "note.txt/parts", dev, expected=404)
        self.req("POST", base + "evil.jpg/complete", dev, {}, expected=404)
        self.req("PUT", video + "/parts/10000", dev, b"x", expected=404)
        self.req("PUT", video + "/parts/0", dev, b"", expected=400)
        # Declare oversize requests without allocating or transmitting a 200 MiB body.
        for route, limit in [(video + "/parts/0", 64 << 20), (video, 200 << 20)]:
            conn = http.client.HTTPConnection("127.0.0.1", PORT, timeout=4)
            try:
                conn.request("PUT", "/api/" + route, headers={
                    "Authorization": "Bearer " + dev, "Content-Length": str(limit + 1)})
                self.assertEqual(conn.getresponse().status, 400)
            finally:
                conn.close()
        original = b"\x00\x00\x00\x18ftypmp42abcd"
        self.req("PUT", video, dev, original)
        self.req("PUT", video + "/parts/0", dev, b"invalid header")
        for body in [{"parts": 1, "bytes": len(b"invalid header")}, {"parts": 1, "bytes": (4 << 30) + 1}]:
            self.req("POST", video + "/complete", dev, body, expected=400)
        self.assertEqual(self.req("GET", video, self.worker), original)

    def test_video_parts_revocation_and_cleanup(self):
        dev = self.upgrade()["token"]
        job = f"jobs/{uuid.uuid4().hex}"
        parts = job + "/files/video.mp4/parts"
        self.req("PUT", parts + "/0", dev, b"part")
        self.req("DELETE", "me", dev)
        self.req("PUT", parts + "/1", dev, b"tail", expected=401)
        self.req("GET", parts, dev, expected=401)
        self.req("POST", job + "/files/video.mp4/complete", dev, {"parts": 1, "bytes": 4}, expected=401)
        self.assertTrue((self.data / job / "parts").is_dir())
        self.req("DELETE", job, self.legacy)
        self.assertFalse((self.data / job / "parts").exists())
        self.req("PUT", parts + "/0", self.legacy, b"again", expected=409)

        # Age a resumable upload beyond the janitor's retention period.
        job = f"jobs/{uuid.uuid4().hex}"
        self.req("PUT", job + "/files/video.mp4/parts/0", self.legacy, b"part")
        self.stop()
        old = time.time() - 8 * 86400
        os.utime(self.data / job, (old, old))
        self.env["PUBFLOW_JANITOR_S"] = "0.05"
        self.start()
        for _ in range(100):
            if not (self.data / job).exists():
                break
            time.sleep(.02)
        self.assertFalse((self.data / job).exists())

    def test_pairing(self):
        issued = self.issue()
        code = issued["code"].lower()
        c = self.claim(code[:4] + " - " + code[4:], name="Jane\n" + "甲" * 50, model="Air\x1b")
        route = f"pairings/{c['id']}"
        row = self.req("GET", route, self.worker)
        self.assertEqual(row["state"], "pending")
        self.assertRegex(row["check"], "^[0-9]{4}$")
        self.assertEqual(row["check"], c["check"])
        self.assertEqual(row["phone"], {"name": "Jane" + "甲" * 36, "model": "Air"})
        self.assertEqual(self.result(c), {"state": "pending"})
        approved = self.req("POST", route + "/approve", self.worker)
        self.assertFalse(any(re.search(rb"pfd_[A-Za-z0-9_-]{43}", f.read_bytes())
                             for f in self.data.rglob("*") if f.is_file()), "approved token on disk")
        first = self.result(c)
        self.assertEqual(first["state"], "approved")
        self.assertEqual(first["device"], approved["device"])
        self.assertRegex(first["device"]["id"], "^d_[0-9a-f]{16}$")
        self.assertTrue(re.fullmatch(r"pfd_[\w-]{43}", first["token"]) is not None)
        self.assertEqual(self.result(c), {"state": "done"})
        token = first["token"]
        self.assertEqual(self.req("GET", "me", token)["publisher"], first["publisher"])
        self.req("GET", "worker", token)
        j = self.job(token)
        self.assertEqual(self.req("GET", f"jobs/{j}", token)["by"], first["device"]["id"])

    def test_pairing_errors(self):
        x = self.issue()
        self.req("POST", f"pairings/{x['id']}/approve", self.worker, expected=409)
        new = self.issue()
        self.req("POST", "pairings/claim", body={"code": x["code"]}, expected=404)
        self.assertEqual(self.req("GET", f"pairings/{x['id']}", self.worker)["state"], "expired")
        self.sql("UPDATE pairings SET expires=0 WHERE id=?", new["id"])
        self.assertEqual(self.req("POST", "pairings/claim", body={"code": new["code"]}, expected=404), {"error": "bad code"})
        x = self.issue()
        c = self.claim(x["code"])
        self.req("POST", "pairings/claim", body={"code": x["code"]}, expected=404)
        path = f"pairings/{c['id']}"
        self.req("POST", path + "/result", body={"poll": "wrong"}, expected=404)
        self.req("POST", path + "/deny", self.worker)
        self.assertEqual(self.result(c), {"state": "denied"})
        self.req("POST", path + "/approve", self.worker, expected=409)
        self.req("POST", "pairings/claim", body=b" " * 4097, expected=400)

    def test_rate_limits(self):
        x = self.issue()
        second = self.req("POST", "publishers", self.worker, {"name": "Second"})
        other = self.issue(second["token"])
        for i in range(30):
            ip = f"192.0.2.{i // 5 + 1}"
            self.req("POST", "pairings/claim", body={"code": "wrong"}, ip=ip, expected=404)
            if i == 4:
                self.req("POST", "pairings/claim", body={"code": x["code"]}, ip=ip, expected=429)
        # Wrong codes count against the source that sent them: 30 from strangers leave everyone else's codes usable
        # (OFFICIAL-RELAY-PLAN「开放前必修」③; they used to expire every waiting code on the relay).
        for row, wk in [(x, self.worker), (other, second["token"])]:
            self.assertEqual(self.req("GET", f"pairings/{row['id']}", wk)["state"], "waiting")
        self.assertEqual(self.claim(other["code"])["publisher"], {"name": "Second"})
        c = self.claim(self.issue()["code"])
        for _ in range(120):
            self.result(c, ip="198.51.100.1")
        self.result(c, ip="198.51.100.1", expected=429)
        self.result(c, ip="198.51.100.2")

    def test_isolation(self):
        second = self.req("POST", "publishers", self.worker, {"name": "Second"})
        wk = second["token"]
        self.assertTrue(re.fullmatch(r"pfw_[\w-]{43}", wk) is not None)
        other = self.req("POST", "devices/local", wk, {"name": "Second tool"})
        ours = self.upgrade()
        self.req("POST", "worker/heartbeat", self.worker, {"name": "Owner"})
        self.assertEqual(self.req("GET", "worker", other["token"])["name"], "Second")
        root = self.data / "pubs" / second["publisher"]["id"]
        self.assertTrue((root / "jobs").is_dir())
        for route in ("install", "publishers"):
            self.assertEqual(self.req("POST", route, wk, expected=403), {"error": "forbidden"})
        self.req("POST", "worker/claim", ours["token"], expected=403)
        self.req("GET", "devices", other["token"], expected=403)
        for local_w, local, foreign_w, foreign in [(wk, other, self.worker, ours), (self.worker, ours, wk, other)]:
            j = self.job(local["token"])
            cap = self.req("POST", "captions", local["token"], {"note": "private"})["id"]
            self.assertFalse(any(d["id"] == local["device"]["id"] for d in self.req("GET", "devices", foreign_w)))
            self.req("DELETE", "devices/" + local["device"]["id"], foreign_w, expected=404)
            self.req("GET", f"jobs/{j}", foreign["token"], expected=404)
            self.req("DELETE", f"jobs/{j}", foreign["token"], expected=404)
            self.req("POST", f"jobs/{j}", foreign["token"], MANIFEST, expected=404)
            self.req("GET", f"jobs/{j}/files/01.jpg", foreign_w, expected=404)
            self.req("POST", f"jobs/{j}/status", foreign_w, {}, expected=404)
            self.req("GET", f"captions/{cap}", foreign["token"], expected=404)
            self.req("POST", f"captions/{cap}", foreign_w, {}, expected=404)
            self.req("POST", "worker/claim", foreign_w, expected=204)
            self.req("POST", "worker/claim-caption", foreign_w, expected=204)
            self.assertEqual(self.req("POST", "worker/claim", local_w)["id"], j)
            self.assertEqual(self.req("POST", "worker/claim-caption", local_w)["id"], cap)
            self.req("PUT", f"jobs/{j}/files/01.jpg", foreign["token"], b"\xff\xd8other")
            self.assertEqual(self.req("GET", f"jobs/{j}", local["token"])["state"], "claimed")
            self.assertEqual(self.req("GET", f"jobs/{j}/files/01.jpg", local_w), JPEG)
            self.assertEqual(self.req("GET", f"jobs/{j}", foreign["token"])["state"], "uploading")
            x = self.issue(local_w)
            self.req("GET", f"pairings/{x['id']}", foreign_w, expected=404)
            self.req("POST", f"pairings/{x['id']}/approve", foreign_w, expected=404)

    def test_space_needs_registration(self):
        owner_space = self.req("POST", "space/enroll", self.worker, {"name": "Mini", "deviceKey": "dk-mini"})["space"]
        added = self.req("POST", "publishers", self.worker, {"name": "Laptop"})
        self.assertEqual(self.req("POST", "space/enroll", added["token"], {"name": "Laptop", "deviceKey": "dk-laptop"})["space"],
                         owner_space)
        stranger = secrets.token_urlsafe(32)
        self.secrets.append(stranger)
        self.sql("INSERT INTO publishers VALUES (?,?,?,?)", "p_" + secrets.token_hex(8), "Stranger",
                 hashlib.sha256(stranger.encode()).hexdigest(), time.time())
        for method, route in [("POST", "space/enroll"), ("GET", "space/devices"), ("GET", "space/projects")]:
            self.assertEqual(self.req(method, route, stranger, {} if method == "POST" else None, expected=403),
                             {"error": "no_space"})
        self.assertNotIn("Stranger", [p["name"] for p in self.req("GET", "space/devices", self.worker)["publishers"]])
        self.stop()
        self.sql("DELETE FROM publisher_spaces")
        self.sql("DELETE FROM meta WHERE key='publisher_spaces_recorded'")
        self.start()
        self.assertEqual(self.req("POST", "space/enroll", added["token"], {"name": "Laptop", "deviceKey": "dk-laptop"})["space"],
                         owner_space)
        self.assertEqual(self.req("GET", "space/devices", self.legacy)["space"], owner_space["id"])

    def test_revoke_and_upgrade(self):
        old = self.job()
        d = self.upgrade()
        tok, did = d["token"], d["device"]["id"]
        self.req("GET", f"jobs/{old}", tok)
        last = self.sql("SELECT last_used FROM devices WHERE id=?", did)[0][0]
        self.req("DELETE", f"jobs/{old}", tok)
        self.assertEqual(self.sql("SELECT last_used FROM devices WHERE id=?", did)[0][0], last)
        self.req("POST", "devices/upgrade", tok, {}, expected=403)
        running = self.job(tok)
        self.req("POST", "worker/claim", self.worker)
        self.req("POST", f"jobs/{running}/status", self.worker, {"state": "running", "platform": "dy"})
        claimed = self.job(tok)
        self.req("POST", "worker/claim", self.worker)
        queued = self.job(tok)
        scheduled = self.job(tok, schedule=iso_ago(-10000))
        other = self.job()
        r = self.req("DELETE", f"devices/{did}", self.worker, {"cancelJobs": True})
        self.assertEqual(r, {"ok": True, "cancelled": 3})
        for j in (claimed, queued, scheduled):
            self.assertEqual(self.req("GET", f"jobs/{j}", self.legacy)["state"], "cancelled")
        self.assertEqual(self.req("GET", f"jobs/{running}", self.legacy)["state"], "claimed")
        self.assertEqual(self.req("GET", f"jobs/{other}", self.legacy)["state"], "queued")
        self.assertEqual(self.req("GET", "worker", tok, expected=401), {"error": "revoked"})
        d = self.upgrade()
        keep = self.job(d["token"])
        self.req("DELETE", "me", d["token"])
        self.req("GET", "me", d["token"], expected=401)
        self.assertEqual(self.req("GET", f"jobs/{keep}", self.legacy)["state"], "queued")

    def test_unused_credentials(self):
        unused = self.upgrade()
        c = self.claim(self.issue()["code"])
        self.req("POST", f"pairings/{c['id']}/approve", self.worker)
        paired = self.result(c)
        used = self.upgrade()
        self.req("GET", "me", used["token"])
        local = self.req("POST", "devices/local", self.worker, {"name": "Tool"})
        self.sql("UPDATE devices SET created=created-90000")
        for d in (unused, paired):
            self.assertEqual(self.req("GET", "me", d["token"], expected=401), {"error": "revoked"})
        self.req("GET", "me", used["token"])
        self.assertEqual(self.req("GET", "me", local["token"])["device"]["kind"], "local")
        self.assertIn(local["device"]["id"], [r["id"] for r in self.req("GET", "devices", self.worker)])
        self.job(local["token"])

    def test_timeout(self):
        worker_file = self.data / "worker.json"
        self.req("POST", "worker/heartbeat", self.worker, {})
        def aged(due_minutes, seen_seconds, scheduled=False):
            jid = self.job(schedule=iso_ago(-3600) if scheduled else None)
            fp = self.data / "jobs" / jid / "status.json"
            change_json(fp, **{"schedule" if scheduled else "submitted": iso_ago(due_minutes * 60)})
            change_json(worker_file, seen=time.time() - seen_seconds)
            return jid
        for minutes, seen, scheduled, expected in [(31, 2000, False, "failed"), (31, 10, False, "queued"),
                                                  (31, 200, False, "queued"), (45, 1000, False, "queued"),
                                                  (31, 2000, True, "failed"), (20, 2000, True, "scheduled")]:
            jid = aged(minutes, seen, scheduled)
            st = self.req("GET", f"jobs/{jid}", self.legacy)
            self.assertEqual(st["state"], expected)
            if expected == "failed":
                self.assertEqual(list(st["platforms"].values()), [{"state": "failed", "message": OFFLINE}] * 2)
            else:
                self.req("DELETE", f"jobs/{jid}", self.legacy)
        for first_beat in (False, True):
            for minutes, expected in [(31, 204), (20, 200)]:
                jid = aged(minutes, 2400, True)
                if first_beat:
                    self.req("POST", "worker/heartbeat", self.worker, {})
                response = self.req("POST", "worker/claim", self.worker, expected=expected)
                if expected == 200:
                    self.assertEqual(response["id"], jid)
                else:
                    self.assertEqual(self.req("GET", f"jobs/{jid}", self.legacy)["state"], "failed")
        jid = aged(31, 2400)
        self.stop()
        self.env["PUBFLOW_JANITOR_S"] = "0.1"
        self.start()
        fp = self.data / "jobs" / jid / "status.json"
        for _ in range(100):
            if json.loads(fp.read_text())["state"] == "failed":
                break
            time.sleep(.02)
        self.assertEqual(json.loads(fp.read_text())["platforms"]["xhs"]["message"], OFFLINE)

    def test_what_a_job_keeps(self):
        """The relay keeps a post's files only while they are needed (12-12, the owner: 「发出去的稿 30 分钟后从服务器删
        （你设备上的原件不动）」; OFFICIAL-RELAY-PLAN 存什么、不存什么): 30 minutes after every platform has its result (or it
        was taken back), a day when some platform did not go out, 2 days once due when its 发布机 never takes it (it fails, so
        nothing claims a job without files); a scheduled one until it is due; an upload never handed in 12 hours; what became
        of a job 30 days. A post can be set at most 7 days ahead. The phone reads a job without files as before."""
        self.req("POST", "worker/heartbeat", self.worker, {})
        wk = self.req("POST", "publishers", self.worker, {"name": "Remote"})["token"]
        remote = self.req("POST", "devices/local", wk, {})["token"]
        remote_root = self.data / "pubs" / self.req("GET", "me", remote)["publisher"]["id"]

        def ended(states, device=None, worker=None):
            jid = self.job(device)
            self.assertEqual(self.req("POST", "worker/claim", worker or self.worker)["id"], jid)
            for plat, state in states.items():
                self.req("POST", f"jobs/{jid}/status", worker or self.worker, {"platform": plat, "state": "running"})
                self.req("POST", f"jobs/{jid}/status", worker or self.worker, {"platform": plat, "state": state})
            return jid
        DONE, PART = {"xhs": "done", "dy": "done"}, {"xhs": "done", "dy": "failed"}
        jobs = {name: ended(states) for name, states in [
            ("done 31 min", DONE), ("done 20 min", DONE), ("failed 23 h", PART), ("failed 25 h", PART),
            ("done 29 days", DONE), ("done 31 days", DONE)]}
        jobs["remote done 31 min"] = ended(DONE, remote, wk)
        jobs["running"] = self.job()
        self.req("POST", "worker/claim", self.worker)
        self.req("POST", f"jobs/{jobs['running']}/status", self.worker, {"platform": "xhs", "state": "running"})
        jobs["cancelled 31 min"] = self.job()
        self.req("DELETE", f"jobs/{jobs['cancelled 31 min']}", self.legacy)
        jobs["unclaimed 49 h"], jobs["unclaimed 47 h"] = self.job(), self.job()
        jobs["scheduled in 6 days"] = self.job(schedule=iso_ago(-6 * 86400))
        for name in ("upload 13 h", "upload 11 h"):
            jobs[name] = uuid.uuid4().hex
            self.req("PUT", f"jobs/{jobs[name]}/files/01.jpg", self.legacy, JPEG)
        before = {name: self.req("GET", f"jobs/{jid}", self.legacy if "remote" not in name else remote)
                  for name, jid in jobs.items() if "upload" not in name}

        self.stop()
        folder = lambda name: (remote_root if "remote" in name else self.data) / "jobs" / jobs[name]
        ago = {"done 31 min": 31 * 60, "done 20 min": 20 * 60, "failed 23 h": 23 * 3600, "failed 25 h": 25 * 3600,
               "done 29 days": 29 * 86400, "done 31 days": 31 * 86400, "remote done 31 min": 31 * 60,
               "cancelled 31 min": 31 * 60}
        for name, seconds in ago.items():
            change_json(folder(name) / "status.json", finished=iso_ago(seconds))
        change_json(folder("running") / "status.json", claimed=iso_ago(3 * 86400), progressed=iso_ago(60))
        for name, hours in (("unclaimed 49 h", 49), ("unclaimed 47 h", 47)):
            change_json(folder(name) / "status.json", submitted=iso_ago(hours * 3600))
        for name, hours in (("upload 13 h", 13), ("upload 11 h", 11)):
            old = time.time() - hours * 3600
            for p in (folder(name) / "files" / "01.jpg", folder(name) / "files", folder(name) / "status.json", folder(name)):
                os.utime(p, (old, old))
        change_json(self.data / "worker.json", seen=time.time())  # the 发布机 is online: nothing fails for being unreachable
        self.env["PUBFLOW_JANITOR_S"] = "0.05"
        self.start()

        files_kept = {"done 20 min", "failed 23 h", "running", "unclaimed 47 h", "scheduled in 6 days", "upload 11 h"}
        files_gone = {"done 31 min", "failed 25 h", "done 29 days", "remote done 31 min", "cancelled 31 min", "unclaimed 49 h"}
        job_gone = {"done 31 days", "upload 13 h"}
        self.assertEqual(files_kept | files_gone | job_gone, set(jobs))
        for _ in range(200):
            if all(not (folder(n) / "files").exists() for n in files_gone) and not any(folder(n).exists() for n in job_gone):
                break
            time.sleep(.025)
        for name in files_kept:
            self.assertTrue((folder(name) / "files" / "01.jpg").is_file(), name)
        for name in files_gone:
            self.assertFalse((folder(name) / "files").exists(), name)
            self.assertTrue((folder(name) / "status.json").is_file(), name)
            self.assertTrue((folder(name) / "manifest.json").is_file(), name)
        for name in job_gone:
            self.assertFalse(folder(name).exists(), name)
        # What the phone reads is as it was; the files are gone for the 发布机 too.
        for name in files_gone - {"unclaimed 49 h"}:
            token = remote if "remote" in name else self.legacy
            st = self.req("GET", f"jobs/{jobs[name]}", token)
            self.assertEqual((st["state"], st["platforms"]), (before[name]["state"], before[name]["platforms"]), name)
            self.req("GET", f"jobs/{jobs[name]}/files/01.jpg", wk if "remote" in name else self.worker, expected=404)
        self.req("GET", f"jobs/{jobs['done 31 days']}", self.legacy, expected=404)
        # Never taken in 2 days: failed, said so, and no 发布机 gets it.
        st = self.req("GET", f"jobs/{jobs['unclaimed 49 h']}", self.legacy)
        self.assertEqual(st["state"], "failed")
        self.assertEqual({v["state"] for v in st["platforms"].values()}, {"failed"})
        self.assertIn("2 天", st["platforms"]["xhs"]["message"])
        self.assertEqual(self.req("GET", f"jobs/{jobs['unclaimed 47 h']}", self.legacy)["state"], "queued")
        self.assertEqual(self.req("GET", f"jobs/{jobs['scheduled in 6 days']}", self.legacy)["state"], "scheduled")
        self.assertEqual(self.req("POST", "worker/claim", self.worker)["id"], jobs["unclaimed 47 h"])
        # Set more than 7 days ahead: refused, in words the phone shows.
        jid = uuid.uuid4().hex
        self.req("PUT", f"jobs/{jid}/files/01.jpg", self.legacy, JPEG)
        code, body = self.call("POST", f"jobs/{jid}", self.legacy, dict(MANIFEST, schedule=iso_ago(-8 * 86400)))
        self.assertEqual(code, 400)
        self.assertIn("7 天", body["error"])

    def test_starts_results_and_sending_again(self):
        """Nothing goes out twice (Codex review 12-01): a start is taken only for a job still the Mac's (not one the
        deadlines gave up, the phone told 「没发出去，可以重发」); a late result counts for a platform that did start; the
        same phone sending a job again is told it is in; taking back twice or after the end is said as such; a Mac
        reporting in after a long silence settles what was overdue first."""
        self.req("POST", "worker/heartbeat", self.worker, {})
        def status(jid, plat, state, expected=200):
            return self.req("POST", f"jobs/{jid}/status", self.worker, {"platform": plat, "state": state}, expected=expected)
        # Claimed and untouched past 10 minutes (a slow download): given up; its start and results are refused.
        jid = self.job()
        self.assertEqual(self.req("POST", "worker/claim", self.worker)["id"], jid)
        change_json(self.data / "jobs" / jid / "status.json", claimed=iso_ago(601))
        self.assertEqual(self.req("GET", f"jobs/{jid}", self.legacy)["state"], "failed")
        status(jid, "xhs", "running", expected=409)
        status(jid, "xhs", "done", expected=409)
        # Started, then silent past the run limit: a late result for it corrects the record; a start for another is refused.
        jid = self.job()
        self.req("POST", "worker/claim", self.worker)
        status(jid, "xhs", "running")
        change_json(self.data / "jobs" / jid / "status.json", progressed=iso_ago(25 * 60 + 5))
        self.assertEqual(self.req("GET", f"jobs/{jid}", self.legacy)["state"], "failed")
        status(jid, "xhs", "done")
        self.assertEqual(self.req("GET", f"jobs/{jid}", self.legacy)["platforms"]["xhs"]["state"], "done")
        status(jid, "dy", "running", expected=409)
        jid = self.job()
        self.req("POST", "worker/claim", self.worker)
        status(jid, "xhs", "running")
        fp = self.data / "jobs" / jid / "status.json"
        st = json.loads(fp.read_text())
        st.pop("started", None)
        st["progressed"] = iso_ago(25 * 60 + 5)
        fp.write_text(json.dumps(st))
        self.assertEqual(self.req("GET", f"jobs/{jid}", self.legacy)["state"], "failed")
        status(jid, "xhs", "done")
        self.assertEqual(self.req("GET", f"jobs/{jid}", self.legacy)["platforms"]["xhs"]["state"], "done")
        # Stopped between platforms (its token, an unconfirmed start): what did not start is given back after 10 minutes.
        jid = self.job()
        self.req("POST", "worker/claim", self.worker)
        status(jid, "xhs", "running")
        status(jid, "xhs", "done")
        change_json(self.data / "jobs" / jid / "status.json", progressed=iso_ago(601))
        st = self.req("GET", f"jobs/{jid}", self.legacy)
        self.assertEqual((st["state"], st["platforms"]["xhs"]["state"], st["platforms"]["dy"]["state"]),
                         ("failed", "done", "failed"))
        # Done: taking it back says it is over, not that it may still go out.
        jid = self.job()
        self.req("POST", "worker/claim", self.worker)
        for plat in ("xhs", "dy"):
            status(jid, plat, "running")
            status(jid, plat, "done")
        code, body = self.call("DELETE", f"jobs/{jid}", self.legacy)
        self.assertEqual((code, body["error"]), (409, "finished"))
        # The same phone submitting again (its first answer lost): in already. Another phone: refused. Taken back twice: ok.
        phone = self.upgrade()["token"]
        jid = uuid.uuid4().hex
        self.req("PUT", f"jobs/{jid}/files/01.jpg", phone, JPEG)
        self.req("POST", f"jobs/{jid}", phone, MANIFEST)
        self.assertTrue(self.req("POST", f"jobs/{jid}", phone, MANIFEST)["again"])
        self.req("POST", f"jobs/{jid}", phone, dict(MANIFEST, title="changed"), expected=409)
        self.req("POST", f"jobs/{jid}", self.legacy, MANIFEST, expected=409)
        self.req("DELETE", f"jobs/{jid}", phone)
        self.req("DELETE", f"jobs/{jid}", phone)
        self.req("POST", f"jobs/{jid}", phone, MANIFEST, expected=409)
        # Back after 40 minutes of silence: a download counts as contact, after what was overdue is given up.
        late = self.job()
        change_json(self.data / "jobs" / late / "status.json", submitted=iso_ago(40 * 60))
        change_json(self.data / "worker.json", seen=time.time() - 2400)
        self.req("GET", f"jobs/{late}/files/01.jpg", self.worker)
        st = self.req("GET", f"jobs/{late}", self.legacy)
        self.assertEqual((st["state"], st["platforms"]["xhs"]), ("failed", {"state": "failed", "message": OFFLINE}))
        self.assertTrue(self.req("GET", "worker", self.legacy)["online"])
        # A revoked phone is turned away from writing.
        self.req("DELETE", "me", phone)
        self.req("POST", "captions", phone, {"note": "x"}, expected=401)
        self.req("DELETE", f"jobs/{late}", phone, expected=401)
        self.req("POST", "worker/check-logins", phone, expected=401)

    def test_old_files_in_place_and_per_publisher_deadlines(self):
        self.stop()
        self.data = self.tmp / "pre-pairing-installation"
        self.db = self.data / "registry.sqlite3"
        self.env["PUBFLOW_RELAY_DATA"] = str(self.data)
        job = self.data / "jobs" / "old-job-0001"
        job.mkdir(parents=True)
        (self.data / "captions").mkdir()
        (self.data / "worker.json").write_text(json.dumps({"name": "Existing Mac", "seen": time.time()}))
        (job / "status.json").write_text(json.dumps({"id": job.name, "state": "queued", "submitted": iso_ago(1860),
                                                    "platforms": {"xhs": {"state": "queued"}}}))
        (self.data / "captions/existing-001.json").write_text(json.dumps({"state": "done", "body": "旧文案"}))
        self.start()
        phone = self.upgrade()
        self.assertEqual(phone["publisher"]["name"], "Existing Mac")
        self.assertEqual(self.req("GET", "captions/existing-001", phone["token"])["body"], "旧文案")
        wk = self.req("POST", "publishers", self.worker, {"name": "Remote"})["token"]
        remote = self.req("POST", "devices/local", wk, {})["token"]
        remote_id = self.req("GET", "me", remote)["publisher"]["id"]
        jid = self.job(remote)
        path = self.data / "pubs" / remote_id / "jobs" / jid / "status.json"
        change_json(path, submitted=iso_ago(1860), platforms={"xhs": {"state": "done"}, "dy": {"state": "queued"}})
        self.req("POST", "worker/claim", wk, expected=204)
        self.assertIsNone(self.req("GET", "worker", remote)["lastSeen"])
        st = self.req("GET", f"jobs/{jid}", remote)
        self.assertEqual(st["platforms"], {"dy": {"state": "failed", "message": OFFLINE}, "xhs": {"state": "done"}})
        self.assertEqual(self.req("GET", "jobs/" + job.name, phone["token"])["state"], "queued")
        self.req("DELETE", "jobs/" + job.name, phone["token"])

    def test_account_details(self):
        read = lambda: self.req("GET", "worker", self.legacy)
        beat = lambda **b: self.req("POST", "worker/heartbeat", self.worker, b)
        old = {"xhs": True, "dy": False}
        beat(logins=old, loginsChecked=100)
        w = read()
        self.assertEqual((w["kind"], w["platforms"], w["logins"]), ("mac", ["xhs", "dy", "sph", "x", "wx"], old))
        self.assertEqual(w["accounts"]["dy"], {"state": "out", "checked": 100})
        other = self.req("POST", "publishers", self.worker, {"name": "另一台"})
        device = self.req("POST", "devices/local", other["token"], {})["token"]
        photo = base64.b64decode(AVATAR)
        rows = {"xhs": {"state": "in", "name": "测试昵称", "number": "test1", "checked": 101,
                        "photo": base64.b64encode(photo).decode()},
                "dy": {"state": "out", "checked": 102},
                "sph": {"state": "unknown", "why": "浏览器有弹窗等人点", "checked": 103}}
        beat(kind="macmini", instance="mini-test", accountsRevision="v1", accounts=rows, logins=old)
        # Unchanged heartbeats omit images. Device can read the avatar after a relay restart.
        beat(kind="macmini", instance="mini-test", accountsRevision="v1", logins=old)
        self.stop()
        self.start()
        w = read()
        self.assertEqual((w["kind"], w["logins"]), ("macmini", old))
        public = dict(rows["xhs"], avatar=True)
        del public["photo"]
        self.assertEqual(w["accounts"], dict(rows, xhs=public))
        avatar = "worker/avatar/xhs"
        self.assertEqual(self.req("GET", avatar, self.legacy), photo)
        self.req("GET", avatar, device, expected=404)
        self.req("GET", avatar, self.worker, expected=403)
        self.req("GET", "worker/avatar/dy", self.legacy, expected=404)
        self.req("POST", "worker/heartbeat", self.legacy, {}, expected=403)
        beat(instance="mini-test", accountsRevision="v1", completedSweep="one")
        self.req("POST", "worker/check-logins", self.legacy)
        self.assertTrue(beat(instance="mini-test", accountsRevision="v1", completedSweep="one")["checkLogins"])
        unknown = {"state": "unknown", "why": "浏览器有弹窗等人点", "checked": 104}
        reply = beat(accountsRevision="v2", completedSweep="two", accounts={p: unknown for p in w["platforms"]})
        self.assertFalse(reply["checkLogins"])
        self.assertTrue(all(a == unknown for a in read()["accounts"].values()))
        beat(logins={"xhs": False})  # downgrade clears the new worker's picture and nickname
        self.req("GET", avatar, self.legacy, expected=404)
        self.assertEqual(read()["accounts"]["xhs"]["state"], "out")

    def test_multi_account_heartbeat(self):
        worker = lambda: self.req("GET", "worker", self.legacy)
        beat = lambda **b: self.req("POST", "worker/heartbeat", self.worker, b)
        base = dict(state="in", checked=100, name="相片", photo=AVATAR)
        extra = dict(base, id="a_0123abcd", name=" 视频 ", number=" 007 ")
        entries = [dict(base, id="default"), extra, extra, dict(extra, id="../default"),
                   dict(extra, id="a_12345678", photo="broken"), dict(extra, id="a_12345679", checked=False)]
        oversized = base64.b64decode(AVATAR)[:-2] + (b"x" * 32768) + b"\xff\xd9"
        entries.append(dict(extra, id="a_ffffffff", photo=base64.b64encode(oversized).decode()))
        entries += [dict(id=f"a_{i:08x}", state="out", checked=100) for i in range(25)]
        revision = dict(capabilities=["account"], accountsRevision="r1")
        beat(**revision, accounts={"xhs": base}, platformAccounts={"xhs": entries}, padding="x" * (310 * 1024))
        beat(**revision)
        self.stop()
        self.start()
        w = worker()
        self.assertEqual(w["capabilities"], ["account"])
        rows = w["platformAccounts"]["xhs"]
        self.assertEqual(len(rows), 20)
        self.assertEqual(rows[0], dict(w["accounts"]["xhs"], id="default"))
        self.assertEqual(rows[1], dict(state="in", checked=100, id=extra["id"], name="视频", number="007", avatar=True))
        self.assertNotIn("avatar", rows[2])
        self.assertNotIn("avatar", rows[3])
        self.assertEqual(rows[4]["id"], "a_00000000")
        for suffix in ("", "/default", "/" + extra["id"]):
            self.assertEqual(self.req("GET", "worker/avatar/xhs" + suffix, self.legacy), base64.b64decode(AVATAR))
        self.req("GET", "worker/avatar/dy/" + extra["id"], self.legacy, expected=404)
        self.req("GET", "worker/avatar/xhs/" + extra["id"], self.worker, expected=403)
        beat(logins={"xhs": True})
        self.assertNotIn("platformAccounts", worker())
        self.assertNotIn("capabilities", worker())
        self.assertEqual(worker()["logins"], {"xhs": True})
        self.req("GET", "worker/avatar/xhs/" + extra["id"], self.legacy, expected=404)

    def test_new_login_confirmation_uses_new_account(self):
        start = {"platform": "xhs", "method": "qr", "account": "new"}
        beat = dict(instance="mini", remoteLogin="qr", capabilities=["account"], accounts={})
        first = dict(id="a_11111111", state="in", checked=100)
        second = dict(id="a_22222222", state="in", checked=101)
        def rows(revision, *items):
            self.req("POST", "worker/heartbeat", self.worker, dict(beat, accountsRevision=revision, platformAccounts={"xhs": items}))
        rows("before", first)
        sid = self.req("POST", "worker/login", self.legacy, start)["id"]
        route = "worker/login/" + sid
        self.assertEqual(self.req("POST", "worker/login", self.legacy, start)["id"], sid)  # the same login is joined
        rows("after", first, second)
        report = dict(instance="mini", revision="after", state="done")
        for wrong in ("default", first["id"], "a_ffffffff"):
            self.req("POST", route + "/report", self.worker, dict(report, account=wrong), expected=400)
        self.req("POST", route + "/report", self.worker, dict(report, account=second["id"]))
        self.assertEqual(self.req("GET", route, self.legacy)["account"], second["id"])
        route = "worker/login/" + self.req("POST", "worker/login", self.legacy, start)["id"]
        other = self.req("POST", "worker/login", self.legacy, dict(start, account=first["id"]))["id"]
        self.assertNotEqual("worker/login/" + other, route)
        ended = self.req("GET", route, self.legacy)
        self.assertEqual((ended["state"], ended["message"]), ("failed", "已改为登录小红书，这次登录已结束"))
        self.req("POST", route + "/report", self.worker, dict(report, state="qr"), expected=409)
        self.assertEqual(self.req("GET", "worker/login/" + other, self.legacy)["state"], "starting")

    def test_account_claim_and_remove(self):
        aid = "a_deadbeef"
        target = dict(platform="xhs", account=aid)
        post = lambda route, token, body, code=200: self.req("POST", route, token, body, expected=code)
        beat = lambda version, rows: post("worker/heartbeat", self.worker, dict(capabilities=["account"],
            accounts={}, accountsRevision=version, platformAccounts={"xhs": rows}))
        remove = lambda body, code=200: post("worker/accounts/remove", self.legacy, body, code)
        entries = [dict(id=aid, checked=1, state="out")]
        beat("one", entries)
        invalid = uuid.uuid4().hex
        self.req("PUT", f"jobs/{invalid}/files/01.jpg", self.legacy, JPEG)
        for bad in ("new", "a_123", "default ", [], None):
            post("jobs/" + invalid, self.legacy, dict(MANIFEST, platforms={"xhs": {"account": bad}}), 400)
        remove(dict(target, account="default"), 400)
        post("worker/accounts/remove", self.worker, target, 403)
        plain = self.job(platforms={"xhs": {"account": "default"}})
        self.assertEqual(post("worker/claim", self.worker, {})["platforms"]["xhs"], {"count": 1, "mode": "images"})
        self.assertEqual(self.req("GET", "jobs/" + plain, self.legacy)["needs"], [])
        jid = self.job(platforms={"xhs": {"account": aid}})
        self.assertEqual(self.req("GET", "jobs/" + jid, self.legacy)["needs"], ["account"])
        post("worker/claim", self.worker, {"can": ["cover"]}, 204)
        self.assertEqual(post("worker/claim", self.worker, {"can": ["account"]})["platforms"]["xhs"]["account"], aid)
        mixed = self.job(platforms={"xhs": {"account": aid}, "dy": {}}, title="两站")
        later = self.job(platforms={"xhs": {"account": aid}}, title="定时", schedule=iso_ago(-3600))
        self.assertEqual({j["id"] for j in remove(target, 409)["jobs"]}, {mixed, later})
        remove(dict(target, force=True))
        remove(target)
        self.assertEqual(beat("two", entries)["removeAccounts"], [target])
        self.assertEqual(self.req("GET", "jobs/" + later, self.legacy)["platforms"]["xhs"]["message"], "所选账号已移除")
        self.assertEqual(list(post("worker/claim", self.worker, {"can": ["account"]})["platforms"]), ["dy"])
        post("jobs/" + mixed + "/status", self.worker, dict(state="done", platform="dy"))
        self.assertEqual(self.req("GET", "jobs/" + mixed, self.legacy)["state"], "failed")
        self.assertEqual(beat("three", [])["removeAccounts"], [])
        remove(target)
        fp = self.data / "worker.json"
        change_json(fp, removals=[dict(target, expires=time.time()-1)])
        self.assertEqual(beat("four", entries)["removeAccounts"], [])

    def test_remote_worker_confirmation(self):
        token = self.tmp / "worker.token"
        token.write_text(self.worker)
        ego = self.tmp / "ego"
        ego.write_text('#!/bin/sh\nexec node "$ACCOUNT_EGO"\n')
        ego.chmod(0o700)
        env = dict(self.env, HOME=str(self.tmp), PUBFLOW_EGO_SPACE="accounts-test",
                   EGO_BROWSER=str(ego), ACCOUNT_EGO=str(REPO / "ops/tests/fixtures/account-ego.cjs"),
                   PUBFLOW_RELAY=f"http://127.0.0.1:{PORT}/api/", PUBFLOW_TOKEN_FILE=str(token))
        proc = subprocess.Popen(["node", REPO / "ops/mac-publisher/worker.mjs"], env=env,
                                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            def wait(get, predicate, timeout=10):
                until = time.monotonic() + timeout
                while time.monotonic() < until:
                    self.assertIsNone(proc.poll())
                    v = get()
                    if predicate(v):
                        return v
                    time.sleep(.08)
                self.fail("test worker did not reach the expected state")

            worker = lambda: self.req("GET", "worker", self.legacy)
            initial = wait(worker, lambda w: "bili" in w["accounts"])
            self.assertIn("bili", initial["platforms"])
            self.assertEqual(initial["logins"], {"xhs": False, "dy": True, "sph": True, "bili": False})
            self.assertEqual(initial["accounts"]["dy"]["number"], "dy_fixture")
            self.assertEqual(initial["accounts"]["sph"]["number"], "gh_fixture@finder")
            sid = self.req("POST", "worker/login", self.legacy, {"platform": "xhs", "method": "qr"})["id"]
            route = "worker/login/" + sid
            state = lambda: self.req("GET", route, self.legacy)
            wait(state, lambda s: s["state"] == "qr", timeout=5)
            self.assertEqual(self.req("GET", route + "/qr", self.legacy), base64.b64decode(PICS[0]))
            self.assertTrue((self.tmp / "shell-seen").exists())
            (self.tmp / "confirmed").touch()
            wait(state, lambda s: s["state"] == "done")
            w = worker()
            self.assertTrue(w["logins"]["xhs"])
            a = w["accounts"]["xhs"]
            self.assertEqual((a["name"], a["number"], a["avatar"]), ("测试-xhs", "red_fixture", True))
            self.assertGreater(a["checked"], initial["accounts"]["xhs"]["checked"])
            self.assertEqual(self.req("GET", "worker/avatar/xhs", self.legacy), base64.b64decode(AVATAR))
            wait(lambda: (self.tmp / "closed").exists(), bool)
            sid = self.req("POST", "worker/login", self.legacy, {"platform": "bili", "method": "qr"})["id"]
            route = "worker/login/" + sid
            qr = wait(state, lambda s: s["state"] == "qr")
            self.assertIn("哔哩哔哩", qr["message"])
            self.assertEqual(self.req("GET", route + "/qr", self.legacy), base64.b64decode(PICS[0]))
            (self.tmp / "confirmed-bili").touch()
            wait(state, lambda s: s["state"] == "done")
            account = worker()["accounts"]["bili"]
            self.assertEqual((account["state"], account["name"], account["number"]), ("in", "测试-bili", "4321"))
            self.assertEqual(self.req("GET", "worker/avatar/bili", self.legacy), base64.b64decode(AVATAR))
        finally:
            proc.terminate()
            proc.wait(timeout=5)

    def test_remote_login(self):
        new = {"method": "qr", "platform": "dy"}
        start = lambda: self.req("POST", "worker/login", self.legacy, new)["id"]
        self.assertEqual(self.req("POST", "worker/login", self.legacy, new, expected=409)["error"], "发布机不在线")
        beat = {"instance": "mini", "remoteLogin": "qr"}
        self.req("POST", "worker/heartbeat", self.worker, beat)
        self.req("POST", "worker/login", self.legacy, dict(new, method="sms"), expected=400)
        self.req("POST", "worker/login", self.legacy, dict(new, platform="mo"), expected=400)
        self.req("POST", "worker/login-wait", self.legacy, beat, expected=403)
        # Idle long poll wakes on creation, even between heartbeats.
        with concurrent.futures.ThreadPoolExecutor() as pool:
            waiting = pool.submit(self.req, "POST", "worker/login-wait", self.worker, beat)
            sid = start()
            self.assertEqual(waiting.result(timeout=3), {"id": sid, "platform": "dy"})
        self.assertEqual(start(), sid)
        route = "worker/login/" + sid
        def status():
            return self.req("GET", route, self.legacy)
        def report(state, expected=200, **fields):
            return self.req("POST", route + "/report", self.worker, dict(beat, state=state, **fields), expected)
        self.assertEqual(status()["state"], "starting")
        self.req("GET", route + "/qr", self.legacy, expected=404)
        self.req("POST", route + "/report", self.legacy, dict(beat, state="done"), expected=403)
        self.req("POST", route + "/code", self.legacy, {"code": "123456"}, expected=400)
        other = self.req("POST", "publishers", self.worker, {})
        stranger = self.req("POST", "devices/local", other["token"], {})["token"]
        self.req("GET", route, stranger, expected=404)
        for encoded in PICS:
            png = base64.b64decode(encoded)
            report("qr", image=encoded)
            self.assertTrue(status()["qr"])
            self.assertEqual(self.req("GET", route + "/qr", self.legacy), png)
        self.req("GET", route + "/qr", stranger, expected=404)
        self.req("POST", route + "/cancel", stranger, {}, expected=404)
        report("done", expected=400, revision="after")
        self.req("POST", "worker/heartbeat", self.worker, dict(beat, logins={"dy": True}, accountsRevision="after",
                 accounts={"dy": {"state": "in", "name": "测试", "checked": time.time()}}))
        report("done", revision="after")
        self.assertEqual(status()["state"], "done")
        self.assertEqual(self.req("GET", "worker", self.legacy)["accounts"]["dy"]["name"], "测试")
        self.req("GET", route + "/qr", self.legacy, expected=404)
        for cancel in (False, True):
            route = "worker/login/" + start()
            report("done", expected=400, revision="after")  # stale pre-session account
            if cancel:
                self.req("POST", route + "/cancel", self.legacy, {})
                self.assertIn("取消", status()["message"])
            else:
                report("failed", message="平台要求完成安全验证")
            self.assertEqual(status()["state"], "failed")
            report("done", expected=409, revision="after")
        self.stop()
        self.env["PUBFLOW_LOGIN_TTL_S"] = ".15"
        self.start()
        route = "worker/login/" + start()
        time.sleep(.22)
        self.assertEqual(status()["state"], "expired")
        report("qr", expected=409)
        self.req("GET", route + "/qr", self.legacy, expected=404)

    def test_heartbeat(self):
        def beat(**fields):
            return self.req("POST", "worker/heartbeat", self.worker, fields)["checkLogins"]
        def read():
            return self.req("GET", "worker", self.legacy)
        self.req("POST", "worker/check-logins", self.legacy)
        self.assertIsNone(read()["lastSeen"])
        fp = self.data / "worker.json"
        requested = json.loads(fp.read_text())["requested"]
        self.req("POST", "worker/check-logins", self.legacy)
        self.assertEqual(json.loads(fp.read_text())["requested"], requested)
        self.assertTrue(beat(instance="A", name="Mini", version="unit", logins={"dy": False}, busy=True,
                             attention="permission_prompt"))
        w = read()
        self.assertTrue(w["busy"] and w["online"])
        self.assertEqual((w["logins"], w["instances"], w["attention"], json.loads(fp.read_text())["version"]),
                         ({"dy": False}, 1, "permission_prompt", "unit"))
        # Answered by the first new check result that reaches the relay after the request, by the relay's clock: here the
        # Mac's clock is an hour behind, and its result still answers. The same result again answers no later request.
        behind = requested - 3600
        self.assertFalse(beat(instance="B", loginsChecked=behind))
        self.assertEqual(read()["loginsChecked"], behind)
        change_json(fp, requested=time.time())
        self.assertTrue(beat(instance="B", loginsChecked=behind))
        self.assertFalse(beat(instance="B", loginsChecked=behind + 60))
        # A request nobody answered in 10 minutes is dropped (one 9 minutes old still stands).
        change_json(fp, requested=time.time() - 540, checkedAt=time.time() - 700)
        self.assertTrue(beat(instance="B", loginsChecked=behind + 60))
        change_json(fp, requested=time.time() - 601, checkedAt=time.time() - 700)
        self.assertFalse(beat(instance="B", loginsChecked=behind + 60))
        self.assertEqual(read()["instances"], 2)
        change_json(fp, instances={"A": time.time() - 181, "B": time.time()}, seen=time.time() - 179)
        self.assertEqual(read()["instances"], 1)
        self.assertTrue(read()["online"])
        change_json(fp, seen=time.time() - 181)
        self.assertFalse(read()["online"])

    def test_concurrent_pairing(self):
        x = self.issue()
        def race(fn):
            gate = threading.Barrier(2)
            def attempt():
                gate.wait(timeout=3)
                return fn()
            with concurrent.futures.ThreadPoolExecutor(2) as pool:
                futures = [pool.submit(attempt) for _ in range(2)]
                return [f.result() for f in futures]
        claims = race(lambda: self.call("POST", "pairings/claim", body={"code": x["code"]}))
        self.assertEqual(sorted(status for status, _ in claims), [200, 404])
        c = next(r for status, r in claims if status == 200)
        self.req("POST", f"pairings/{c['id']}/approve", self.worker)
        results = race(lambda: self.result(c))
        self.assertEqual(sorted(r["state"] for r in results), ["approved", "done"])
        self.assertEqual(sum("token" in r for r in results), 1)

    def test_lost_approval(self):
        for restart in (True, False):
            c = self.claim(self.issue()["code"])
            d = self.req("POST", f"pairings/{c['id']}/approve", self.worker)["device"]
            if restart:
                self.stop()
                self.start()
            else:
                self.sql("UPDATE pairings SET expires=0 WHERE id=?", c["id"])
            self.assertEqual(self.result(c), {"state": "expired"})
            self.assertEqual(self.sql("SELECT revoked FROM devices WHERE id=?", d["id"]), [(1,)])

    def test_pair_cli(self):
        tf = self.tmp / "worker.token"
        tf.write_text(self.worker)
        env = dict(os.environ, HOME=str(self.tmp), PUBFLOW_TOKEN_FILE=str(tf),
                   PUBFLOW_PAIR_GUI="0", PUBFLOW_NO_NOTIFY="1", PUBFLOW_RELAY=f"http://127.0.0.1:{PORT}/api/")
        cmd = ["node", REPO / "ops/mac-publisher/pair.mjs"]
        output = []
        def cli(*args, umask=-1):
            r = subprocess.run(cmd + list(args), stdin=subprocess.DEVNULL, capture_output=True,
                               text=True, env=env, timeout=10, umask=umask)
            self.assertEqual(r.returncode, 0)
            output.extend((r.stdout, r.stderr))
            return r.stdout
        for allow in (True, False):
            with subprocess.Popen(cmd, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                  stderr=subprocess.STDOUT, text=True) as proc:
                lines = queue.Queue()
                def collect():
                    for line in proc.stdout:
                        output.append(line)
                        lines.put(line)
                reader = threading.Thread(target=collect)
                reader.start()
                try:
                    first = lines.get(timeout=5)
                    printed = re.search(r"([A-Z2-9]{4}-[A-Z2-9]{4})", first)
                    self.assertTrue(printed is not None, "expected a printed pairing code")
                    c = self.claim(printed[1], name='手机 " & 测试', model="Air")
                    self.assertIn(c["check"], lines.get(timeout=6))
                    proc.stdin.write("\n" if allow else "n\n")
                    proc.stdin.flush()
                    for _ in range(60):
                        r = self.result(c)
                        if r["state"] != "pending":
                            break
                        time.sleep(.1)
                    self.assertEqual(proc.wait(timeout=10), 0)
                finally:
                    proc.kill()
                    reader.join(3)
            self.assertEqual(r["state"], "approved" if allow else "denied")
            self.assertTrue(any(("已配对" if allow else "已拒绝") in line for line in output))
            if allow:
                phone = r["token"]
                jid = self.job(phone)
        self.assertIn('手机 " & 测试', cli("--list"))
        cli("--revoke", '手机 " & 测试', "--cancel-jobs")
        self.req("GET", "me", phone, expected=401)
        self.assertEqual(self.req("GET", f"jobs/{jid}", self.legacy)["state"], "cancelled")
        local = self.tmp / "local.token"
        cli("--local-device", str(local), umask=0o777)
        self.assertEqual(stat.S_IMODE(local.stat().st_mode), 0o600)
        token = local.read_text().strip()
        self.secrets.append(token)
        self.assertEqual(self.req("GET", "me", token)["device"]["kind"], "local")
        self.assertFalse(any(secret in line for secret in self.credentials + [token] for line in output),
                         "credential in pair.mjs output")


if __name__ == "__main__":
    unittest.main(verbosity=2)
