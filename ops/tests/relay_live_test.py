"""Relay side of Live Photos: the phone uploads NN.mov next to NN.jpg, a 小红书 or 朋友圈 job asks for "live" mode with
the list of videos, the relay checks it strictly and serves the videos to the Mac only.

usage: python3 ops/tests/relay_live_test.py <repo root>   (starts relay.py on 127.0.0.1:18093 with a temp data dir)
"""
import hashlib, http.client, json, os, subprocess, sys, tempfile, time, urllib.request, uuid
repo = sys.argv[1]
tmp = tempfile.mkdtemp()
data, cred = os.path.join(tmp, "data"), os.path.join(tmp, "cred")
os.makedirs(cred)
dev, wk = "dev-" + uuid.uuid4().hex, "wk-" + uuid.uuid4().hex
json.dump({"device": hashlib.sha256(dev.encode()).hexdigest(), "worker": hashlib.sha256(wk.encode()).hexdigest()},
          open(os.path.join(cred, "tokens.json"), "w"))
env = dict(os.environ, PUBFLOW_RELAY_DATA=data, PUBFLOW_RELAY_PORT="18093", CREDENTIALS_DIRECTORY=cred)
srv = subprocess.Popen([sys.executable, os.path.join(repo, "ops/relay/relay.py")], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
time.sleep(1.2)
B = "http://127.0.0.1:18093/api/"
fails = []


def call(method, path, tok, body=None, ctype=None, raw=False):
    req = urllib.request.Request(B + path, method=method, data=body)
    req.add_header("Authorization", "Bearer " + tok)
    if ctype: req.add_header("Content-Type", ctype)
    try:
        with urllib.request.urlopen(req) as r:
            t = r.read(); return r.status, (t if raw else json.loads(t) if t else None)
    except urllib.error.HTTPError as e:
        return e.code, json.loads(e.read() or b"null")


def ok(name, cond, extra=""):
    print(("PASS " if cond else "FAIL ") + name, extra)
    if not cond: fails.append(name)


jpg = b"\xff\xd8" + b"0" * 200
mov = b"\x00\x00\x00\x14ftypqt  \x00\x00\x00\x00qt  " + b"\x00\x00\x00\x08wide" + os.urandom(3000)


def upload(jid, n_images, movs):
    for i in range(1, n_images + 1):
        assert call("PUT", f"jobs/{jid}/files/{i:02d}.jpg", dev, jpg, "image/jpeg")[0] == 200
    for name in movs:
        code, r = call("PUT", f"jobs/{jid}/files/{name}", dev, mov, "video/quicktime")
        assert code == 200, (name, code, r)


def submit(jid, n_images, plats, **extra):
    m = {"id": jid, "title": "t", "body": "b", "tags": [], "images": [f"{i:02d}.jpg" for i in range(1, n_images + 1)],
         "platforms": plats, "confirm": True, **extra}
    return call("POST", f"jobs/{jid}", dev, json.dumps(m).encode(), "application/json")


def put_declared(jid, name, declared):
    """Announces a body of `declared` bytes and sends none: the relay must refuse on the size alone."""
    c = http.client.HTTPConnection("127.0.0.1", 18093, timeout=10)
    c.putrequest("PUT", f"/api/jobs/{jid}/files/{name}")
    c.putheader("Authorization", "Bearer " + dev); c.putheader("Content-Length", str(declared)); c.endheaders()
    r = c.getresponse(); body = json.loads(r.read() or b"null"); c.close()
    return r.status, body


try:
    # uploads
    j = uuid.uuid4().hex[:16]
    upload(j, 3, ["01.mov", "03.mov"])
    ok(".mov upload stored", os.path.isfile(os.path.join(data, "jobs", j, "files", "03.mov")))
    code, r = call("PUT", f"jobs/{j}/files/02.mov", dev, b"\xff\xd8not a video at all", "video/quicktime")
    ok("not a QuickTime/MP4 -> 400", code == 400 and "QuickTime" in r["error"], r)
    ok("refused upload leaves nothing behind", not os.path.exists(os.path.join(data, "jobs", j, "files", "02.mov"))
       and not os.path.exists(os.path.join(data, "jobs", j, "files", "02.mov.part")))
    code, r = put_declared(j, "02.mov", 41 * 1024 * 1024)
    ok("oversized .mov -> 400", code == 400 and r == {"error": "bad size"}, r)
    code, r = call("PUT", f"jobs/{j}/files/1.mov", dev, mov, "video/quicktime")
    ok("badly named .mov -> 404", code == 404)
    code, r = call("PUT", f"jobs/{j}/files/01.mov", wk, mov, "video/quicktime")
    ok("worker cannot upload", code == 403 and r == {"error": "forbidden"})

    # strict manifests (none of these submit the job)
    bad = [
        ("live on 抖音", {"dy": {"mode": "live", "count": 3, "live": ["01.mov"]}}, "bad live platform"),
        ("empty live list", {"xhs": {"mode": "live", "count": 3, "live": []}}, "bad live list"),
        ("video beyond count", {"xhs": {"mode": "live", "count": 2, "live": ["03.mov"]}}, "bad live list"),
        ("video without its image", {"xhs": {"mode": "live", "count": 3, "live": ["04.mov"]}}, "bad live list"),
        ("duplicate video", {"xhs": {"mode": "live", "count": 3, "live": ["01.mov", "01.mov"]}}, "bad live list"),
        ("not a .mov name", {"xhs": {"mode": "live", "count": 3, "live": ["01.jpg"]}}, "bad live list"),
        ("video not uploaded", {"xhs": {"mode": "live", "count": 3, "live": ["01.mov", "02.mov"]}}, "missing live videos"),
        ("count not a number", {"xhs": {"mode": "live", "count": "3", "live": ["01.mov"]}}, "bad live platform"),
        ("count zero", {"xhs": {"mode": "live", "count": 0, "live": ["01.mov"]}}, "bad live platform"),
    ]
    for name, plats, err in bad:
        code, r = submit(j, 3, plats)
        ok("refused: " + name, code == 400 and r == {"error": err}, r)
    code, st = call("GET", f"jobs/{j}", dev)
    ok("refused manifests leave the job uploading", st["state"] == "uploading")

    # a good one, with 抖音 images in the same job
    code, r = submit(j, 3, {"xhs": {"mode": "live", "count": 3, "live": ["03.mov", "01.mov"]}, "dy": {"count": 3, "mode": "images"}})
    ok("live job accepted", code == 200 and r["state"] == "queued", r)
    code, r = call("PUT", f"jobs/{j}/files/02.mov", dev, mov, "video/quicktime")
    ok(".mov after submit -> 409", code == 409)
    code, m = call("POST", "worker/claim", wk)
    ok("claim returns the live manifest", code == 200 and m["id"] == j
       and m["platforms"]["xhs"] == {"mode": "live", "count": 3, "live": ["01.mov", "03.mov"]}
       and m["platforms"]["dy"] == {"count": 3, "mode": "images"}, m and m.get("platforms"))
    code, body = call("GET", f"jobs/{j}/files/03.mov", wk, raw=True)
    ok("worker downloads the video", code == 200 and body == mov, f"{len(body or b'')} bytes")
    code, r = call("GET", f"jobs/{j}/files/03.mov", dev)
    ok("phone cannot download videos", code == 403 and r == {"error": "forbidden"})
    code, r = call("GET", f"jobs/{j}/files/02.mov", wk)
    ok("missing video -> 404", code == 404)

    # up to 18 images; 19 is refused
    j2 = uuid.uuid4().hex[:16]
    upload(j2, 19, ["19.mov"])
    code, r = submit(j2, 19, {"xhs": {"mode": "live", "live": ["19.mov"]}})
    ok("19 images in live mode refused", code == 400 and r == {"error": "bad live platform"}, r)
    code, r = submit(j2, 19, {"xhs": {"mode": "live", "count": 18, "live": ["19.mov"]}})
    ok("video of the 19th image is outside 18", code == 400 and r == {"error": "bad live list"}, r)
    upload(j2, 0, ["18.mov"])
    code, r = submit(j2, 19, {"xhs": {"mode": "live", "count": 18, "live": ["18.mov"]}})
    ok("18 images in live mode accepted", code == 200, r)

    j4 = uuid.uuid4().hex[:16]
    upload(j4, 10, ["02.mov", "10.mov"])
    code, r = submit(j4, 10, {"mo": {"mode": "live", "live": ["02.mov"]}})
    ok("10 images in 朋友圈 live mode refused", code == 400 and r == {"error": "bad live platform"}, r)
    code, r = submit(j4, 10, {"mo": {"mode": "live", "count": 9, "live": ["10.mov"]}})
    ok("朋友圈 video of the 10th image is outside 9", code == 400 and r == {"error": "bad live list"}, r)
    code, r = submit(j4, 10, {"mo": {"mode": "live", "count": 9, "live": ["02.mov"], "visibility": "friends"}})
    ok("朋友圈 live job accepted", code == 200 and r["state"] == "queued", r)
    # The 18-image job above is still queued ahead of it.
    for _ in range(3):
        code, m = call("POST", "worker/claim", wk)
        if code != 200 or m["id"] == j4:
            break
    ok("claim returns the 朋友圈 live manifest", code == 200 and m["id"] == j4
       and m["platforms"]["mo"] == {"mode": "live", "count": 9, "live": ["02.mov"], "visibility": "friends"}, m and m.get("platforms"))

    # the old image jobs are unchanged
    j3 = uuid.uuid4().hex[:16]
    upload(j3, 2, [])
    code, r = submit(j3, 2, {"xhs": {"count": 2, "mode": "images"}})
    ok("plain image job still accepted", code == 200, r)
finally:
    srv.terminate()
print("%d failed" % len(fails) if fails else "all passed")
sys.exit(1 if fails else 0)
