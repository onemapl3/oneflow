#!/usr/bin/env python3
"""End-to-end test for Cross-Device Space protocol in ops/relay/space.py + relay.py."""
import gzip
import hashlib
import json
import os
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request

REPO = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
RELAY_PY = os.path.join(REPO, "ops", "relay", "relay.py")

FAKE_JPG = b"\xff\xd8\xff\xe0\x00\x10JFIF\x00\x01\x01\x00\x00\x01\x00\x01\x00\x00\xff\xd9"


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def make_pfpack(items):
    buf = bytearray(b"PFTH")
    buf += struct.pack(">HH", 1, len(items))
    for item_id, jpeg in items:
        id_b = item_id.encode("utf-8")
        buf += struct.pack(">H", len(id_b)) + id_b
        buf += struct.pack(">I", len(jpeg)) + jpeg
    return bytes(buf)


def req(base, path, method="GET", token=None, body=None, headers=None, timeout=15):
    hdrs = dict(headers or {})
    if token:
        hdrs["Authorization"] = f"Bearer {token}"
    data = None
    if isinstance(body, (dict, list)):
        data = json.dumps(body).encode("utf-8")
        hdrs.setdefault("Content-Type", "application/json")
    elif isinstance(body, (bytes, bytearray)):
        data = bytes(body)
    r = urllib.request.Request(base + path, data=data, headers=hdrs, method=method)
    try:
        with urllib.request.urlopen(r, timeout=timeout) as resp:
            return resp.status, dict(resp.headers), resp.read()
    except urllib.error.HTTPError as e:
        return e.code, dict(e.headers), e.read()


def main():
    tmp = tempfile.mkdtemp(prefix="pf-space-test-")
    proc = None
    try:
        cred = os.path.join(tmp, "cred")
        data = os.path.join(tmp, "data")
        os.makedirs(cred)
        os.makedirs(data)
        wk_tok = "wk_owner_test"
        dev_tok = "dev_legacy_test"
        with open(os.path.join(cred, "tokens.json"), "w") as f:
            json.dump({
                "worker": hashlib.sha256(wk_tok.encode()).hexdigest(),
                "device": hashlib.sha256(dev_tok.encode()).hexdigest(),
            }, f)
        port = free_port()
        env = dict(os.environ)
        env.update({
            "PUBFLOW_RELAY_DATA": data,
            "PUBFLOW_RELAY_PORT": str(port),
            "CREDENTIALS_DIRECTORY": cred,
            "PUBFLOW_SPACE_ONLINE_S": "15",
            "PUBFLOW_MUTATE_WAIT_S": "1.5",
            "PUBFLOW_JANITOR_S": "60",
        })
        proc = subprocess.Popen([sys.executable, "-I", RELAY_PY], env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        base = f"http://127.0.0.1:{port}/api/"
        for _ in range(40):
            try:
                st, _, _ = req(base, "health", timeout=2)
                if st == 200:
                    break
            except Exception:
                time.sleep(0.15)
        else:
            raise AssertionError("relay failed to start")

        st, _, raw = req(base, "publishers", "POST", token=wk_tok, body={"name": "Test Laptop"})
        assert st == 200, (st, raw)
        m5_pub = json.loads(raw)
        m5_wk = m5_pub["token"]
        m5_pub_id = m5_pub["publisher"]["id"]

        st, _, raw = req(base, "space/enroll", "POST", token=m5_wk, body={
            "name": "Test Laptop", "kind": "macbook", "sharesProjects": True, "deviceKey": "dk-laptop"
        })
        assert st == 200, (st, raw)
        m5_info = json.loads(raw)
        m5_tok = m5_info["token"]
        m5_mid = m5_info["member"]["id"]
        assert m5_info["member"]["publisherId"] == m5_pub_id

        st, _, raw = req(base, "space/enroll", "POST", token=dev_tok, body={
            "name": "iPhone 17 Pro", "kind": "iphone", "sharesProjects": False, "deviceKey": "dk-phone"
        })
        assert st == 200, (st, raw)
        phone_info = json.loads(raw)
        phone_tok = phone_info["token"]
        assert phone_info["space"]["id"] == m5_info["space"]["id"]

        st, _, raw = req(base, "space/invites", "POST", token=m5_tok)
        assert st == 200, raw
        inv = json.loads(raw)
        st, _, raw = req(base, "space/invites/claim", "POST", body={
            "code": inv["code"], "device": {"name": "M1 Pro", "kind": "macbook"}
        })
        assert st == 200, raw
        claimed = json.loads(raw)
        st, _, _ = req(base, f"space/invites/{inv['id']}/approve", "POST", token=m5_tok)
        assert st == 200
        st, _, raw = req(base, f"space/invites/{inv['id']}/result", "POST", body={"poll": claimed["poll"]})
        assert st == 200
        m1_res = json.loads(raw)
        assert m1_res["state"] == "approved" and m1_res["token"].startswith("pfs_")

        pid = "11111111-2222-3333-4444-555555555555"
        catalog = {
            "id": pid,
            "name": "辰山植物园 500 张",
            "revision": 1,
            "volumes": ["EOS_DIGITAL"],
            "items": [
                {"id": f"file:item-{i}", "w": 6000, "h": 4000, "remote": {"filename": f"IMG_{i:04d}.CR3", "bytes": 38000000}}
                for i in range(5)
            ],
            "collections": [],
            "drafts": [],
        }
        gz_cat = gzip.compress(json.dumps(catalog).encode("utf-8"))
        st, _, raw = req(base, f"space/projects/{pid}", "PUT", token=m5_tok, body=gz_cat,
                         headers={"Content-Type": "application/json", "Content-Encoding": "gzip"})
        assert st == 200, (st, raw)

        bundle0 = make_pfpack([(f"file:item-{i}", FAKE_JPG + bytes([i])) for i in range(5)])
        # Append EOI cleanly: place byte before EOI
        bundle0 = make_pfpack([(f"file:item-{i}", FAKE_JPG[:-2] + bytes([0xFE, 0x00, 0x03, i]) + b"\xff\xd9") for i in range(5)])
        st, _, raw = req(base, f"space/projects/{pid}/thumbs/0", "PUT", token=m5_tok, body=bundle0,
                         headers={"Content-Type": "application/octet-stream"})
        assert st == 200, (st, raw)
        assert json.loads(raw)["count"] == 5

        # Phone lists projects, fetches gzipped catalog (and 304), fetches bundle0 + single thumb
        st, _, raw = req(base, "space/projects", "GET", token=phone_tok)
        assert st == 200
        projs = json.loads(raw)["projects"]
        assert len(projs) == 1 and projs[0]["id"] == pid and projs[0]["origin"]["online"] is True
        assert projs[0]["thumbBundles"] == 1

        st, hdrs, raw = req(base, f"space/projects/{pid}", "GET", token=phone_tok, headers={"Accept-Encoding": "gzip"})
        assert st == 200 and hdrs.get("Content-Encoding") == "gzip"
        assert json.loads(gzip.decompress(raw))["name"] == "辰山植物园 500 张"
        etag = hdrs.get("ETag")
        st, _, _ = req(base, f"space/projects/{pid}", "GET", token=phone_tok, headers={"If-None-Match": etag})
        assert st == 304

        st, _, b_out = req(base, f"space/projects/{pid}/thumbs/0", "GET", token=phone_tok)
        assert st == 200 and b_out == bundle0
        st, _, t2 = req(base, f"space/projects/{pid}/thumb/file:item-2", "GET", token=phone_tok)
        assert st == 200 and t2.startswith(b"\xff\xd8")

        # 4. Zero-poll Rendezvous preview GET + immediate server deletion!
        preview_bytes = FAKE_JPG[:-2] + b"\xff\xfe\x00\x08PREVIEW!" + b"\xff\xd9"
        origin_log = []

        def origin_worker():
            st_w, _, r_w = req(base, "space/pull/wait?timeout=10", "POST", token=m5_tok, timeout=15)
            assert st_w == 200, (st_w, r_w)
            reqs = json.loads(r_w)["requests"]
            origin_log.extend(reqs)
            for rq in reqs:
                if rq["kind"] == "media":
                    tid = rq["payload"]["transferId"]
                    st_u, _, _ = req(base, f"space/transfers/{tid}", "PUT", token=m5_tok, body=preview_bytes,
                                     headers={"Content-Type": "image/jpeg"})
                    assert st_u == 200

        th = threading.Thread(target=origin_worker)
        th.start()
        time.sleep(0.1)
        t0 = time.monotonic()
        st, hdrs, got = req(base, f"space/media/{m5_mid}/{pid}/file:item-0?tier=preview&maxPixel=1600", "GET", token=phone_tok)
        elapsed_ms = (time.monotonic() - t0) * 1000
        th.join(timeout=5)
        assert st == 200 and got == preview_bytes, (st, len(got))
        assert elapsed_ms < 2000, f"rendezvous too slow: {elapsed_ms}ms"
        # Verify server immediately deleted transient transfer directory!
        troot = os.path.join(data, "spaces", m5_info["space"]["id"], "transfers")
        leftover = os.listdir(troot) if os.path.isdir(troot) else []
        assert leftover == [], f"transient preview not deleted: {leftover}"

        # 5. Async original download with chunked upload + Range GET + DELETE cleanup
        orig_payload = os.urandom(300_000)
        orig_sha = hashlib.sha256(orig_payload).hexdigest()
        st, _, raw = req(base, "space/media/request", "POST", token=phone_tok, body={
            "origin": m5_mid, "projectId": pid, "itemId": "file:item-1", "tier": "original"
        })
        assert st == 200
        tid = json.loads(raw)["transferId"]

        st, _, raw = req(base, "space/pull/wait?timeout=5", "POST", token=m5_tok)
        assert st == 200
        assert json.loads(raw)["requests"][0]["payload"]["transferId"] == tid
        # Upload in 3 parts
        for i in range(3):
            chunk = orig_payload[i * 100_000:(i + 1) * 100_000]
            st, _, _ = req(base, f"space/transfers/{tid}/parts/{i}", "PUT", token=m5_tok, body=chunk)
            assert st == 200
        st, _, raw = req(base, f"space/transfers/{tid}/complete", "POST", token=m5_tok, body={
            "parts": 3, "bytes": len(orig_payload), "filename": "IMG_0001.CR3", "contentType": "application/octet-stream"
        })
        assert st == 200 and json.loads(raw)["sha256"] == orig_sha

        st, _, raw = req(base, f"space/transfers/{tid}/status?wait=5", "GET", token=phone_tok)
        assert st == 200 and json.loads(raw)["state"] == "ready"
        # 2-range download
        st1, _, p1 = req(base, f"space/transfers/{tid}", "GET", token=phone_tok, headers={"Range": "bytes=0-149999"})
        st2, _, p2 = req(base, f"space/transfers/{tid}", "GET", token=phone_tok, headers={"Range": "bytes=150000-299999"})
        assert st1 == 206 and st2 == 206 and (p1 + p2) == orig_payload
        st, _, _ = req(base, f"space/transfers/{tid}", "DELETE", token=phone_tok)
        assert st == 200
        assert not os.path.exists(os.path.join(troot, tid))

        # 6. Synchronous project mutation via Rendezvous
        def mutate_worker():
            st_w, _, r_w = req(base, "space/pull/wait?timeout=10", "POST", token=m5_tok)
            assert st_w == 200
            rq = json.loads(r_w)["requests"][0]
            assert rq["kind"] == "mutate"
            st_r, _, _ = req(base, f"space/pull/{rq['id']}/reply", "POST", token=m5_tok, body={"ok": True, "revision": 2})
            assert st_r == 200

        th = threading.Thread(target=mutate_worker)
        th.start()
        time.sleep(0.1)
        st, _, raw = req(base, f"space/projects/{pid}/mutate", "POST", token=phone_tok, body={
            "baseRevision": 1, "patch": {"op": "setFlag", "ids": ["file:item-0"], "flag": True}
        })
        th.join(timeout=5)
        assert st == 200 and json.loads(raw)["revision"] == 2

        st, _, _ = req(base, f"space/projects/{pid}", "DELETE", token=m5_tok)
        assert st == 200
        st, _, raw = req(base, "space/projects", "GET", token=phone_tok)
        assert pid not in [p["id"] for p in json.loads(raw)["projects"]]
        th = threading.Thread(target=mutate_worker)
        th.start()
        time.sleep(0.1)
        st, _, raw = req(base, f"space/projects/{pid}/mutate", "POST", token=phone_tok, body={
            "baseRevision": 2, "patch": {"op": "stars", "ids": ["file:item-0"], "stars": 4}
        })
        th.join(timeout=5)
        assert st == 200, (st, raw)
        st, _, _ = req(base, f"space/projects/{pid}", "PUT", token=m5_tok, body=gz_cat,
                       headers={"Content-Encoding": "gzip", "Content-Type": "application/json"})
        assert st == 200
        st, _, raw = req(base, "space/projects", "GET", token=phone_tok)
        assert pid in [p["id"] for p in json.loads(raw)["projects"]]

        st, _, raw = req(base, "space/devices", "GET", token=m5_tok)
        assert st == 200
        mini_pub = next(p["id"] for p in json.loads(raw)["publishers"] if p["id"] != m5_pub_id)
        jid = "cross-job-0001"
        st, _, _ = req(base, f"space/relay/{mini_pub}/jobs/{jid}/files/01.jpg", "PUT", token=m5_tok, body=FAKE_JPG,
                       headers={"Content-Type": "image/jpeg"})
        assert st == 200
        st, _, raw = req(base, f"space/relay/{mini_pub}/jobs/{jid}", "POST", token=m5_tok, body={
            "confirm": True, "dry": True, "images": ["01.jpg"], "title": "跨机交稿测试",
            "platforms": {"xhs": {"mode": "images", "count": 1}}
        })
        assert st == 200, (st, raw)
        # Mini's existing worker token claims the job unmodified!
        st, _, raw = req(base, "worker/claim", "POST", token=wk_tok, body={"can": []})
        assert st == 200 and json.loads(raw)["id"] == jid

        # 8. Fast mutate timeout (no waiting 25s when origin vanished without /offline)
        t_mut = time.monotonic()
        st, _, raw = req(base, f"space/projects/{pid}/mutate", "POST", token=phone_tok, body={
            "baseRevision": 2, "patch": {"op": "stars", "ids": ["file:item-0"], "stars": 5}
        })
        mut_elapsed = time.monotonic() - t_mut
        assert st == 504 and json.loads(raw)["error"] == "origin_timeout", (st, raw)
        assert json.loads(raw).get("pickedUp") is False, raw
        assert mut_elapsed < 4.0, f"mutate timeout too slow: {mut_elapsed:.2f}s"

        # 9. pull/wait empty timeout must NOT refresh last_seen (eliminates dead-origin +50s ghost online window)
        st, _, raw = req(base, "space/devices", "GET", token=phone_tok)
        assert st == 200
        seen_before = next(d["lastSeen"] for d in json.loads(raw)["devices"] if d["id"] == m5_mid)
        time.sleep(0.2)
        t_enter = time.time()
        st, _, _ = req(base, "space/pull/wait?timeout=1.5", "POST", token=m5_tok, timeout=6)
        assert st == 204
        st, _, raw = req(base, "space/devices", "GET", token=phone_tok)
        seen_after = next(d["lastSeen"] for d in json.loads(raw)["devices"] if d["id"] == m5_mid)
        assert seen_after >= seen_before and (seen_after - t_enter) < 0.8, (
            f"pull/wait timeout erroneously refreshed last_seen at exit: enter={t_enter}, after={seen_after}"
        )

        # 10. Dynamic online window per client heartbeatSec (legacy clients without heartbeatSec keep ONLINE_WINDOW_S)
        st, _, raw = req(base, "space/heartbeat", "POST", token=m5_tok, body={"heartbeatSec": 2})
        assert st == 200
        hb_resp = json.loads(raw)
        assert hb_resp["onlineWindowSec"] == 9.0, hb_resp
        m1_tok = m1_res["token"]
        m1_mid = m1_res["member"]["id"]
        st, _, raw = req(base, "space/heartbeat", "POST", token=m1_tok, body={})
        assert st == 200 and json.loads(raw)["onlineWindowSec"] == 15.0, raw

        # 11. Origin goes offline -> wakes waiting pull/wait immediately AND immediate 409 origin_offline
        pull_done = []

        def waiting_pull():
            t0_p = time.monotonic()
            s_p, _, _ = req(base, "space/pull/wait?timeout=10", "POST", token=m5_tok, timeout=15)
            pull_done.append((s_p, time.monotonic() - t0_p))

        th = threading.Thread(target=waiting_pull)
        th.start()
        time.sleep(0.2)
        st, _, _ = req(base, "space/offline", "POST", token=m5_tok)
        assert st == 200
        th.join(timeout=3)
        assert pull_done and pull_done[0][0] == 204 and pull_done[0][1] < 2.0, f"pull/wait did not wake on /offline: {pull_done}"

        st, _, raw = req(base, f"space/media/{m5_mid}/{pid}/file:item-0?tier=preview", "GET", token=phone_tok)
        assert st == 409 and json.loads(raw)["error"] == "origin_offline"
        st, _, raw = req(base, f"space/projects/{pid}/mutate", "POST", token=phone_tok, body={"baseRevision": 2, "patch": {}})
        assert st == 409 and json.loads(raw)["error"] == "origin_offline"

        pic = b"\x89PNG\r\n\x1a\n" + os.urandom(64)
        pic_sha = hashlib.sha256(pic).hexdigest()
        st, _, raw = req(base, "space/markfiles/" + pic_sha, "GET", token=phone_tok, headers={"X-Check-Only": "1"})
        assert st == 200 and json.loads(raw)["exists"] is False
        st, _, raw = req(base, "space/markfiles/" + pic_sha, "PUT", token=phone_tok, body=b"x" + pic)
        assert st == 400, "a file must match its sha256"
        st, _, _ = req(base, "space/markfiles/" + pic_sha, "PUT", token=phone_tok, body=pic)
        assert st == 200
        mark = lambda name, pic_name=None: {"id": "x", "name": name, "mark": {"sign": True, "source": {"kind": "image", "id": pic_name}} if pic_name else {"sign": True}}
        phone_doc = {
            "marks": {
                "A-1": {"added": 100.0, "updated": 100.0, "saved": mark("图片水印", "pic-a.png")},
                "B-2": {"added": 99.0, "updated": 100.0, "saved": mark("松树林")},
            },
            "removed": {}, "files": {"pic-a.png": pic_sha, "../evil": pic_sha},
            "kits": {"studio": {"updated": 50.0, "files": {"kit.json": pic_sha, "leaf.png": pic_sha}}},
        }
        st, _, raw = req(base, "space/marks", "POST", token=phone_tok, body=phone_doc)
        assert st == 200, raw
        merged = json.loads(raw)
        assert set(merged["marks"]) == {"A-1", "B-2"} and merged["files"] == {"pic-a.png": pic_sha}, merged
        assert merged["kits"]["studio"]["files"]["leaf.png"] == pic_sha
        rev = merged["rev"]
        st, _, raw = req(base, f"space/marks?rev={rev}", "GET", token=m5_tok)
        assert st == 200 and json.loads(raw).get("unchanged") is True
        st, _, raw = req(base, "space/marks", "POST", token=m5_tok, body={"marks": {}, "removed": {}, "files": {}, "kits": {}})
        got = json.loads(raw)
        assert st == 200 and set(got["marks"]) == {"A-1", "B-2"} and got["rev"] == rev, got
        st, _, body = req(base, "space/markfiles/" + pic_sha, "GET", token=m5_tok)
        assert st == 200 and body == pic
        st, _, raw = req(base, "space/marks", "POST", token=m5_tok, body={"marks": {}, "removed": {"B-2": 200.0}})
        assert set(json.loads(raw)["marks"]) == {"A-1"}
        st, _, raw = req(base, "space/marks", "POST", token=phone_tok, body=phone_doc)
        got = json.loads(raw)
        assert set(got["marks"]) == {"A-1"} and got["removed"]["B-2"] == 200.0, got
        # Renamed on the phone later (updated 300): the new name wins on every device.
        renamed = dict(phone_doc["marks"]["A-1"], updated=300.0, saved=mark("我的签名图", "pic-a.png"))
        st, _, raw = req(base, "space/marks", "POST", token=phone_tok, body={"marks": {"A-1": renamed}})
        st, _, raw = req(base, "space/marks", "GET", token=m5_tok)
        assert json.loads(raw)["marks"]["A-1"]["saved"]["name"] == "我的签名图"
        # The janitor leaves them: they are kept for good, not a transfer.
        assert os.path.isfile(os.path.join(data, "spaces", m5_info["space"]["id"], "marks", "files", pic_sha))

        def take_one(kind):
            st_w, _, r_w = req(base, "space/pull/wait?timeout=10", "POST", token=m5_tok, timeout=15)
            assert st_w == 200, st_w
            rq = json.loads(r_w)["requests"][0]
            assert rq["kind"] == kind, rq
            return rq["payload"]

        st, _, _ = req(base, "space/heartbeat", "POST", token=m5_tok, body={})
        assert st == 200
        st, _, raw = req(base, "space/commands", "POST", token=phone_tok, body={
            "id": "cmd_test0001", "origin": m5_mid, "projectId": pid, "jobId": "job-1",
            "targetPublisher": "p_ipad", "recipe": {"post": {"id": "P1"}},
        })
        assert st == 200, (st, raw)
        got = take_one("command")
        assert got.get("commandId") == "cmd_test0001", got
        assert got["projectId"] == pid and got["jobId"] == "job-1" and got["targetPublisher"] == "p_ipad"
        assert got["recipe"] == {"post": {"id": "P1"}}
        st, _, _ = req(base, "space/commands/cmd_test0001", "DELETE", token=phone_tok)
        assert st == 200
        got = take_one("cancel_command")
        assert got.get("commandId") == "cmd_test0001", got

        # A route that answers without reading its body (here GET health) must not leave it on a kept-open connection:
        # behind Caddy and the Cloudflare tunnel the next request on it came back 501.
        import http.client
        c = http.client.HTTPConnection("127.0.0.1", port, timeout=10)
        for i in range(3):
            c.request("GET", "/api/health", body=b"x" * 20 if i == 0 else None)
            r = c.getresponse()
            r.read()
            assert r.status == 200, (i, r.status)
        c.close()

        print(f"PASS relay_space_test (rendezvous preview latency: {elapsed_ms:.1f} ms, fast mutate timeout: {mut_elapsed:.2f}s)")
    finally:
        if proc:
            proc.terminate()
            proc.wait(timeout=5)
        shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    main()
