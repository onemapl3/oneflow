"""Relay job life cycle without the Mac: a claim that never starts fails after 10 minutes, an unstarted
claim can be taken back (and the Mac's later report is refused), a run that goes quiet fails after 25 minutes,
normal jobs finish, and a caption the Mac never answers fails after 6 minutes.

usage: python3 ops/tests/relay_jobs_test.py <repo root>   (starts relay.py on 127.0.0.1:18091 with a temp data dir)
"""
import hashlib, json, os, subprocess, sys, tempfile, time, urllib.request, uuid, io
from datetime import datetime, timedelta, timezone
repo = sys.argv[1]
tmp = tempfile.mkdtemp()
data, cred = os.path.join(tmp, "data"), os.path.join(tmp, "cred")
os.makedirs(cred)
dev, wk = "dev-" + uuid.uuid4().hex, "wk-" + uuid.uuid4().hex
json.dump({"device": hashlib.sha256(dev.encode()).hexdigest(), "worker": hashlib.sha256(wk.encode()).hexdigest()},
          open(os.path.join(cred, "tokens.json"), "w"))
env = dict(os.environ, PUBFLOW_RELAY_DATA=data, PUBFLOW_RELAY_PORT="18091", CREDENTIALS_DIRECTORY=cred)
srv = subprocess.Popen([sys.executable, os.path.join(repo, "ops/relay/relay.py")], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
time.sleep(1.2)
B = "http://127.0.0.1:18091/api/"
def call(method, path, tok, body=None, ctype=None):
    req = urllib.request.Request(B + path, method=method, data=body)
    req.add_header("Authorization", "Bearer " + tok)
    if ctype: req.add_header("Content-Type", ctype)
    try:
        with urllib.request.urlopen(req) as r:
            t = r.read(); return r.status, (json.loads(t) if t else None)
    except urllib.error.HTTPError as e:
        return e.code, json.loads(e.read() or b"null")
jpg = b"\xff\xd8" + b"0" * 200
def new_job(schedule=None):
    jid = uuid.uuid4().hex[:16]
    assert call("PUT", f"jobs/{jid}/files/01.jpg", dev, jpg, "image/jpeg")[0] == 200
    m = {"id": jid, "title": "t", "body": "b", "tags": [], "images": ["01.jpg"], "platforms": {"xhs": {"count": 1, "mode": "images"}}, "confirm": True}
    if schedule: m["schedule"] = schedule
    code, r = call("POST", f"jobs/{jid}", dev, json.dumps(m).encode(), "application/json")
    assert code == 200, r
    return jid
def age(jid, key, minutes):
    fp = os.path.join(data, "jobs", jid, "status.json"); st = json.load(open(fp))
    st[key] = (datetime.now(timezone.utc) - timedelta(minutes=minutes)).isoformat(timespec="seconds"); json.dump(st, open(fp, "w"))
ok = lambda name, cond, extra="": print(("PASS " if cond else "FAIL ") + name, extra)
try:
    # 1. claimed, never started, 11 minutes later -> failed
    j1 = new_job(); code, m = call("POST", "worker/claim", wk); ok("claim returns the job", code == 200 and m["id"] == j1)
    code, st = call("GET", f"jobs/{j1}", dev); ok("fresh claim stays claimed", st["state"] == "claimed")
    age(j1, "claimed", 11)
    code, st = call("GET", f"jobs/{j1}", dev); ok("quiet claim fails after 10 min", st["state"] == "failed" and st["platforms"]["xhs"]["state"] == "failed", st["platforms"]["xhs"].get("message"))
    # 2. claimed and untouched -> phone can take it back; the Mac's later report is refused
    j2 = new_job(); call("POST", "worker/claim", wk)
    code, r = call("DELETE", f"jobs/{j2}", dev); ok("cancel an unstarted claimed job", code == 200, r)
    code, r = call("POST", f"jobs/{j2}/status", wk, json.dumps({"platform": "xhs", "state": "running"}).encode(), "application/json")
    ok("Mac report after cancel is refused", code == 409, r)
    # 3. started -> cannot cancel; quiet for 26 minutes -> failed with the check-the-platform message
    j3 = new_job(); call("POST", "worker/claim", wk)
    code, r = call("POST", f"jobs/{j3}/status", wk, json.dumps({"platform": "xhs", "state": "running"}).encode(), "application/json"); ok("running report accepted", code == 200)
    code, r = call("DELETE", f"jobs/{j3}", dev); ok("cannot cancel once running", code == 409)
    code, st = call("GET", f"jobs/{j3}", dev); ok("running job not expired early", st["state"] == "claimed")
    age(j3, "progressed", 26)
    code, st = call("GET", f"jobs/{j3}", dev); ok("hung run fails after 25 min", st["state"] == "failed", st["platforms"]["xhs"].get("message"))
    # 4. normal finish still works
    j4 = new_job(); call("POST", "worker/claim", wk)
    call("POST", f"jobs/{j4}/status", wk, json.dumps({"platform": "xhs", "state": "running"}).encode(), "application/json")
    call("POST", f"jobs/{j4}/status", wk, json.dumps({"platform": "xhs", "state": "done", "message": "已发布"}).encode(), "application/json")
    code, st = call("GET", f"jobs/{j4}", dev); ok("normal job ends done", st["state"] == "done")
    # 5. caption the Mac never answers
    code, r = call("POST", "captions", dev, json.dumps({"note": "x", "platform": "mo"}).encode(), "application/json"); cid = r["id"]
    code, c = call("POST", "worker/claim-caption", wk); ok("caption claimed with platform", code == 200 and c["request"]["platform"] == "mo")
    fp = os.path.join(data, "captions", cid + ".json"); cj = json.load(open(fp)); cj["created"] -= 7 * 60; json.dump(cj, open(fp, "w"))
    code, c = call("GET", f"captions/{cid}", dev); ok("quiet caption fails after 6 min", c["state"] == "failed", c.get("error"))
    # 6. 朋友圈 (mo) and visibility: private passes through, public is left out, bad values are refused
    def submit(plats, n=1):
        jid = uuid.uuid4().hex[:16]
        names = [f"{i:02d}.jpg" for i in range(1, n + 1)]
        for nm in names:
            call("PUT", f"jobs/{jid}/files/{nm}", dev, jpg, "image/jpeg")
        m = {"id": jid, "title": "t", "body": "b", "tags": [], "images": names, "platforms": plats, "confirm": True}
        return jid, call("POST", f"jobs/{jid}", dev, json.dumps(m).encode(), "application/json")
    j6, (code, r) = submit({"mo": {"count": 12, "visibility": "private"}, "xhs": {"count": 12, "visibility": "public"}}, 12)
    ok("moments job accepted", code == 200, r)
    man = json.load(open(os.path.join(data, "jobs", j6, "manifest.json")))
    ok("moments capped at 9 images", man["platforms"]["mo"]["count"] == 9, man["platforms"]["mo"])
    ok("private visibility kept", man["platforms"]["mo"].get("visibility") == "private")
    ok("public visibility left out", "visibility" not in man["platforms"]["xhs"])
    _, (code, r) = submit({"xhs": {"visibility": "everyone"}})
    ok("unknown visibility refused", code == 400, r)
    _, (code, r) = submit({"mo": {"mode": "video"}})
    ok("moments video refused", code == 400, r)
    jv = uuid.uuid4().hex[:16]
    mv = {"id": jv, "title": "t", "body": "b", "tags": [], "images": [], "platforms": {"xhs": {"mode": "video"}}, "confirm": True}
    code, r = call("POST", f"jobs/{jv}", dev, json.dumps(mv).encode(), "application/json")
    ok("xhs video without the file refused", code in (400, 409), r)
    mp4 = b"\x00\x00\x00\x18ftypmp42" + b"0" * 200
    code, r = call("PUT", f"jobs/{jv}/files/video.mp4", dev, mp4, "video/mp4")
    ok("xhs video uploaded", code == 200, r)
    code, r = call("POST", f"jobs/{jv}", dev, json.dumps(mv).encode(), "application/json")
    ok("xhs video job accepted", code == 200, r)
    man = json.load(open(os.path.join(data, "jobs", jv, "manifest.json")))
    ok("xhs video manifest", man["platforms"]["xhs"] == {"mode": "video", "video": "video.mp4"}, man["platforms"])
    _, (code, r) = submit({"sph": {"count": 1, "mode": "images"}})
    ok("sph images refused", code == 400, r)
    js = uuid.uuid4().hex[:16]
    call("PUT", f"jobs/{js}/files/video.mp4", dev, mp4, "video/mp4")
    ms = {"id": js, "title": "t", "body": "b", "tags": [], "images": [],
          "platforms": {"sph": {"mode": "video", "visibility": "private"}, "dy": {"mode": "video"}}, "confirm": True}
    code, r = call("POST", f"jobs/{js}", dev, json.dumps(ms).encode(), "application/json")
    ok("sph video job accepted", code == 200, r)
    man = json.load(open(os.path.join(data, "jobs", js, "manifest.json")))
    ok("sph video manifest", man["platforms"]["sph"] == {"mode": "video", "video": "video.mp4", "visibility": "private"}, man["platforms"])
    jc = uuid.uuid4().hex[:16]
    call("PUT", f"jobs/{jc}/files/video.mp4", dev, mp4, "video/mp4")
    mc = {"id": jc, "title": "t", "body": "b", "tags": [], "images": [],
          "platforms": {"xhs": {"mode": "video", "cover": "cover.jpg"}, "dy": {"mode": "video", "cover": "cover.jpg"}, "sph": {"mode": "video"}},
          "confirm": True}
    code, r = call("POST", f"jobs/{jc}", dev, json.dumps(mc).encode(), "application/json")
    ok("cover without the file refused", code == 400 and r.get("error") == "missing cover", r)
    code, r = call("PUT", f"jobs/{jc}/files/cover.jpg", dev, b"GIF89a" + b"0" * 50, "image/jpeg")
    ok("cover that is not a JPEG refused", code == 400, r)
    code, r = call("PUT", f"jobs/{jc}/files/cover.jpg", dev, jpg, "image/jpeg")
    ok("cover uploaded", code == 200, r)
    bad = json.loads(json.dumps(mc)); bad["platforms"]["dy"]["cover"] = "01.jpg"
    code, r = call("POST", f"jobs/{jc}", dev, json.dumps(bad).encode(), "application/json")
    ok("cover under another name refused", code == 400, r)
    _, (code, r) = submit({"xhs": {"count": 1, "mode": "images", "cover": "cover.jpg"}})
    ok("cover on images refused", code == 400, r)
    code, r = call("POST", f"jobs/{jc}", dev, json.dumps(mc).encode(), "application/json")
    ok("video job with cover accepted", code == 200, r)
    man = json.load(open(os.path.join(data, "jobs", jc, "manifest.json")))
    ok("cover in the manifest of the platforms naming it",
       man["platforms"]["xhs"] == {"mode": "video", "video": "video.mp4", "cover": "cover.jpg"}
       and man["platforms"]["dy"].get("cover") == "cover.jpg" and "cover" not in man["platforms"]["sph"], man["platforms"])
    req = urllib.request.Request(B + f"jobs/{jc}/files/cover.jpg"); req.add_header("Authorization", "Bearer " + wk)
    with urllib.request.urlopen(req) as resp:
        ok("the Mac downloads the cover", resp.read() == jpg)
    code, r = call("PUT", f"jobs/{jc}/files/cover.jpg", dev, jpg, "image/jpeg")
    ok("no cover replaced after submit", code == 409, r)
    code, r = call("POST", "captions", dev, json.dumps({"note": "x", "platform": "sph"}).encode(), "application/json")
    code, c = call("POST", "worker/claim-caption", wk)
    ok("sph caption keeps its platform", code == 200 and c["request"]["platform"] == "sph", c)
    jp = uuid.uuid4().hex[:16]
    call("PUT", f"jobs/{jp}/files/01.jpg", dev, jpg, "image/jpeg")
    mp = {"id": jp, "title": "t", "body": "b", "tags": [], "images": ["01.jpg"], "place": " 共青森林公园 " + "园" * 80,
          "platforms": {"xhs": {"count": 1, "mode": "images"}}, "confirm": True}
    code, r = call("POST", f"jobs/{jp}", dev, json.dumps(mp).encode(), "application/json")
    man = json.load(open(os.path.join(data, "jobs", jp, "manifest.json")))
    ok("place passes to the Mac", code == 200 and man["place"].startswith("共青森林公园") and len(man["place"]) == 60, man.get("place"))
    man = json.load(open(os.path.join(data, "jobs", j4, "manifest.json")))
    ok("no place is empty", man.get("place") == "", man.get("place"))
    got = []
    while True:
        code, m = call("POST", "worker/claim", wk)
        if code != 200: break
        got.append(m["id"])
    ok("a Mac that cannot set covers never gets the cover job", jc not in got and len(got) > 0, len(got))
    for bad in ({"can": True}, {"can": {"cover": False}}, {"can": [1]}):
        code, r = call("POST", "worker/claim", wk, json.dumps(bad).encode(), "application/json")
        ok(f"claim with can={bad['can']!r} refused", code == 400, r)
    # A cover job queued before `needs` was noted is still told by its manifest.
    sf = os.path.join(data, "jobs", jc, "status.json"); st = json.load(open(sf)); st.pop("needs", None); json.dump(st, open(sf, "w"))
    code, m = call("POST", "worker/claim", wk)
    ok("an older cover job is not handed to a Mac that cannot set covers", code == 204, m)
    code, m = call("POST", "worker/claim", wk, json.dumps({"can": ["cover"]}).encode(), "application/json")
    ok("a Mac that can set covers gets it", code == 200 and m["id"] == jc and m["platforms"]["xhs"].get("cover") == "cover.jpg", m and m.get("id"))
    call("POST", "worker/heartbeat", wk, json.dumps({"name": "M", "logins": {"sph": True, "zz": True}}).encode(), "application/json")
    code, w = call("GET", "worker", dev)
    ok("sph login passes the heartbeat", code == 200 and (w or {}).get("logins", {}).get("sph") is True and "zz" not in (w or {}).get("logins", {}), w)

    # A scheduled submission is claimed again for verification. Both receipts must name the skipped topics.
    def worker(path, payload):
        code, result = call("POST", path, wk, json.dumps(payload).encode(), "application/json")
        assert code == 200, (path, code, result)
        return result

    worker("worker/heartbeat", {"name": "M", "capabilities": ["nativeSchedule"]})
    scheduled = new_job((datetime.now(timezone.utc) + timedelta(hours=2)).isoformat(timespec="seconds"))
    status = f"jobs/{scheduled}/status"
    assert worker("worker/claim", {"can": ["nativeSchedule"]})["id"] == scheduled
    worker(status, {"platform": "xhs", "state": "running"})
    note = "话题没选上，已跳过：#摄影、#秋天。"
    worker(status, {"platform": "xhs", "state": "awaiting_schedule", "submitted": {"at": time.time() * 1000, "topicNote": note}})
    assert note in call("GET", f"jobs/{scheduled}", dev)[1]["platforms"]["xhs"]["message"]
    age(scheduled, "schedule", 1)
    assert worker("worker/claim", {"can": ["nativeSchedule"]})["id"] == scheduled
    worker(status, {"platform": "xhs", "state": "running"})
    worker(status, {"platform": "xhs", "state": "done", "message": "已发布。"})
    assert call("GET", f"jobs/{scheduled}", dev)[1]["platforms"]["xhs"]["message"] == "已发布。" + note
    print("PASS scheduled result retains skipped topics")
finally:
    srv.terminate()
