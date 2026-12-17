#!/usr/bin/env python3
"""Strangers on the official relay: someone else's devices on the same relay never see or change the owner's, and
nobody can make the relay fall over or cost money past its month.

- The sweep: a stranger, with each of its own keys (a space member's pfs_, a 发布机's pfw_, a phone's pfd_, and none),
  asks every route of relay.py, space.py and model_proxy.py with the owner's ids in it. No reply carries the owner's
  names or files, no read of the owner's things answers 2xx, and afterwards the owner's files, rows, transfer, command and
  project are as they were. The routes are checked against the code: a route the table misses fails the test.
- A project with the owner's project id, a stranger deleting the owner's transfer, a gzip bomb (the server stays up and
  small, the owner's transfer is still there), 30 wrong invitation codes from one source (IPv6 by its /64), too many
  waits at once, install pages and the gateway route off, 300 MB of long-term storage per space.
- Past the month: uploads, big commands, the project's catalog, the 水印 list and the model route are refused in Chinese
  with a code; posts already handed in are still taken until 20% more; the owner is not touched. Past the disk's floor
  nothing long-term is written, posts still go up.

usage: python3 ops/tests/relay_tenants_test.py <repo root>   (starts relay.py on a free port with a temp data dir)
"""
import ast, gzip, hashlib, json, os, re, resource, shutil, socket, sqlite3, struct, subprocess, sys, tempfile, threading
import time, urllib.error, urllib.request, zlib
from datetime import datetime, timezone

repo = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else os.path.join(os.path.dirname(__file__), "..", ".."))
RELAY = os.path.join(repo, "ops", "relay")
tmp = tempfile.mkdtemp(prefix="pf-tenants-")
data, cred = os.path.join(tmp, "data"), os.path.join(tmp, "cred")
os.makedirs(cred)
wk, dev = "wk-owner-" + os.urandom(8).hex(), "dev-owner-" + os.urandom(8).hex()
json.dump({"worker": hashlib.sha256(wk.encode()).hexdigest(), "device": hashlib.sha256(dev.encode()).hexdigest()},
          open(os.path.join(cred, "tokens.json"), "w"))
with socket.socket() as s_:
    s_.bind(("127.0.0.1", 0))
    port = s_.getsockname()[1]
B = f"http://127.0.0.1:{port}/api/"
ENV = dict(os.environ, PUBFLOW_RELAY_DATA=data, PUBFLOW_RELAY_PORT=str(port), CREDENTIALS_DIRECTORY=cred,
           PUBFLOW_OFFICIAL_RELAY="1", PUBFLOW_JANITOR_S="3600", PUBFLOW_CLAIMS_PER_MINUTE="1000",
           PUBFLOW_SPACE_STORE_MB="1", PUBFLOW_RENDEZVOUS_WAIT_S="1", PUBFLOW_MUTATE_WAIT_S="1",
           PUBFLOW_SPACE_ONLINE_S="600", PUBFLOW_MODEL_UPSTREAM_PROXY="http://127.0.0.1:9",
           PUBFLOW_MODEL_GATEWAY="127.0.0.1:9")
OWN = "主人甲乙丙"
STRANGER_SPACE = "s_stranger"
srv = None
failed = []


def ok(name, cond, extra=""):
    print(("PASS " if cond else "FAIL ") + name, "" if cond else repr(extra)[:400], flush=True)
    if not cond:
        failed.append(name)


def start(**more):
    global srv
    log = open(os.path.join(tmp, "relay.log"), "ab")
    srv = subprocess.Popen([sys.executable, os.path.join(RELAY, "relay.py")], env=dict(ENV, **more),
                           stdout=log, stderr=log)
    for _ in range(80):
        try:
            urllib.request.urlopen(B + "health", timeout=1)
            return
        except OSError:
            time.sleep(0.1)
    raise SystemExit("relay did not start: see " + os.path.join(tmp, "relay.log"))


def stop():
    srv.terminate()
    srv.wait()


def call(method, path, tok=None, body=None, headers=None, timeout=10):
    h = dict(headers or {})
    if tok:
        h["Authorization"] = "Bearer " + tok
    if isinstance(body, (dict, list)):
        body = json.dumps(body, ensure_ascii=False).encode()
        h.setdefault("Content-Type", "application/json")
    req = urllib.request.Request(B + path, data=body, headers=h, method=method)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, r.read()
    except urllib.error.HTTPError as e:
        return e.code, e.read()
    except (socket.timeout, TimeoutError, urllib.error.URLError, ConnectionError) as e:
        return "timeout" if "timed out" in str(e) else "closed", b""


def j(raw):
    try:
        return json.loads(raw)
    except (ValueError, TypeError):
        return None


def chinese_refusal(st, raw, status, code):
    b = j(raw) or {}
    return (st == status and b.get("code") == code and any("一" <= c <= "鿿" for c in b.get("error", ""))
            and (status != 429 or b.get("resetAt", 0) > time.time()))


def pfpack(items):
    buf = bytearray(b"PFTH") + struct.pack(">HH", 1, len(items))
    for item_id, jpeg in items:
        buf += struct.pack(">H", len(item_id.encode())) + item_id.encode() + struct.pack(">I", len(jpeg)) + jpeg
    return bytes(buf)


def jpg(tag, n):
    return b"\xff\xd8" + tag + os.urandom(n) + b"\xff\xd9"


def post_job(tok, jid, pic, title):
    st, r = call("PUT", f"jobs/{jid}/files/01.jpg", tok, pic, {"Content-Type": "image/jpeg"})
    if st != 200:
        return st, r
    return call("POST", f"jobs/{jid}", tok, {"id": jid, "title": title, "body": OWN if OWN in title else "b", "tags": [],
                                              "images": ["01.jpg"], "platforms": {"xhs": {"count": 1, "mode": "images"}},
                                              "confirm": True})


# ---------------------------------------------------------------- every route the code has is in the table

def route_words():
    """Route words compared against the request path in the request handlers (a new route adds one)."""
    names = {"p", "parts", "path", "tail", "job_parts", "raw_path", "sub", "suffix"}
    funcs = {"relay.py": {"do_GET", "do_PUT", "do_POST", "do_DELETE", "do_HEAD"},
             "space.py": {"handle", "_handle_transfer", "_space_relay_job"}}
    words = set()

    def mentions(node):
        return any(isinstance(n, ast.Name) and n.id in names for n in ast.walk(node))

    def strings(node):
        return [n.value for n in ast.walk(node) if isinstance(n, ast.Constant) and isinstance(n.value, str)]

    for fname, wanted in funcs.items():
        for fn in ast.walk(ast.parse(open(os.path.join(RELAY, fname)).read())):
            if not (isinstance(fn, ast.FunctionDef) and fn.name in wanted):
                continue
            for node in ast.walk(fn):
                if isinstance(node, ast.Compare) and mentions(node):
                    words.update(strings(node))
                elif isinstance(node, ast.Call) and isinstance(node.func, ast.Attribute):
                    if node.func.attr == "startswith" and mentions(node.func.value):
                        words.update(strings(node))
                    if node.func.attr == "file_parts_route":
                        words.update(strings(node))
                elif isinstance(node, ast.Call) and isinstance(node.func, ast.Name) and node.func.id == "file_parts_route":
                    words.update(strings(node))
    mp = ast.parse(open(os.path.join(RELAY, "model_proxy.py")).read())
    for node in mp.body:
        if isinstance(node, ast.Assign) and any(isinstance(t, ast.Name) and t.id in ("ROUTES", "GATEWAY_ROUTES", "PREFIX", "GATEWAY_PREFIXES")
                                                for t in node.targets):
            if isinstance(node.value, ast.Dict):
                words.update(k.elts[1].value for k in node.value.keys)
            else:
                words.update(strings(node.value))
    segs = set()
    for w in words:
        segs.update(x for x in w.split("/") if re.fullmatch(r"[a-z][a-z0-9.-]*", x))
    return segs


# ---------------------------------------------------------------- the routes, with the owner's ids

ROUTES = [
    # relay.py
    ("GET", "health"), ("GET", "install/{inst}"), ("GET", "install/{inst}/manifest.plist"), ("GET", "lan"), ("GET", "me"),
    ("GET", "devices"), ("GET", "pairings/{prid}"), ("GET", "worker/avatar/xhs"), ("GET", "worker/avatar/mo/x"),
    ("GET", "worker/login/{lid}"), ("GET", "worker/login/{lid}/qr"), ("GET", "worker"), ("GET", "jobs/{jid}"),
    ("GET", "jobs/{jid}/scan/xhs"), ("GET", "jobs/{jid}/files/01.jpg/parts"), ("GET", "jobs/{jid}/files/01.jpg"),
    ("GET", "jobs/{jid}/files/video.mp4"), ("GET", "jobs/{jid}/files/cover.jpg"), ("GET", "jobs/{jid}/files/music.m4a"),
    ("GET", "captions/{cid}"),
    ("PUT", "jobs/{jid}/files/01.jpg/parts/0", b"\xff\xd8x"), ("PUT", "jobs/{jid}/files/02.jpg", b"\xff\xd8x"),
    ("POST", "worker/login", {"platform": "xhs", "method": "qr"}), ("POST", "worker/login-wait", {"instance": "i9"}),
    ("POST", "worker/login/{lid}/report", {"state": "failed"}), ("POST", "worker/login/{lid}/cancel", {}),
    ("POST", "worker/login/{lid}/code", {"code": "1"}), ("POST", "pairings/claim", {"code": "WRONG123"}),
    ("POST", "pairings/{prid}/approve", {}), ("POST", "pairings/{prid}/deny", {}), ("POST", "pairings/{prid}/result", {"poll": "x"}),
    ("POST", "worker/check-logins", {}), ("POST", "worker/switch", {"platform": "xhs", "account": "default"}),
    ("POST", "worker/accounts/remove", {"platform": "xhs", "account": "a1"}), ("POST", "worker/use", {"platform": "xhs"}),
    ("POST", "devices/upgrade", {"phone": {"name": "x"}}), ("POST", "devices/local", {"name": "x"}), ("POST", "pairings", {}),
    ("POST", "publishers", {"name": "x"}), ("POST", "jobs/{jid}/files/01.jpg/complete", {}),
    ("POST", "jobs/{jid}", {"id": "{jid}", "title": "t", "images": ["01.jpg"], "platforms": {"xhs": {"count": 1}}}),
    ("POST", "install", b"x" * 64), ("POST", "captions", {"note": "x"}), ("POST", "worker/heartbeat", {"name": "x"}),
    ("POST", "worker/claim", {}), ("POST", "worker/claim-caption", {}), ("POST", "jobs/{jid}/status", {"state": "done"}),
    ("POST", "captions/{cid}", {"text": "x"}),
    ("DELETE", "devices/{did}"), ("DELETE", "jobs/{jid}"),
    # space.py
    ("GET", "space/invites/{iid}"), ("GET", "space/devices"), ("GET", "space/projects"), ("GET", "space/projects/{pid}"),
    ("GET", "space/projects/{pid}/thumbs/0"), ("GET", "space/projects/{pid}/thumb/file:item-0"),
    ("GET", "space/media/{mid}/{pid}/file:item-0?tier=preview"), ("GET", "space/transfers/{tid}/status"),
    ("GET", "space/transfers/{tid}"), ("GET", "space/transfers/{tid}/parts"), ("GET", "space/marks"),
    ("GET", "space/markfiles/{sha}"), ("GET", "space/assets/{asha}"), ("GET", "space/commands/{cmd}"),
    ("GET", "space/relay/{opub}/jobs/{jid}"), ("GET", "space/relay/{opub}/jobs/{jid}/files/01.jpg/parts"),
    ("HEAD", "space/markfiles/{sha}"), ("HEAD", "space/assets/{asha}"),
    ("PUT", "space/projects/{pid}", "catalog"), ("PUT", "space/projects/{pid}/thumbs/0", "bundle"),
    ("PUT", "space/transfers/{tid}", b"x" * 16), ("PUT", "space/transfers/{tid}/parts/0", b"x" * 16),
    ("PUT", "space/markfiles/{sha}", b"x" * 16), ("PUT", "space/assets/{asha}", b"x" * 16),
    ("PUT", "space/relay/{opub}/jobs/{jid}/files/01.jpg", b"\xff\xd8x"),
    ("PUT", "space/relay/{opub}/jobs/{jid}/files/01.jpg/parts/0", b"\xff\xd8x"),
    ("POST", "space/invites/claim", {"code": "WRONG123", "device": {"name": "x", "kind": "iphone"}}),
    ("POST", "space/invites/{iid}/result", {"poll": "x"}), ("POST", "space/enroll", {"name": "x", "kind": "iphone"}),
    ("POST", "space/invites", {}), ("POST", "space/invites/{iid}/approve", {}), ("POST", "space/invites/{iid}/deny", {}),
    ("POST", "space/heartbeat", {}), ("POST", "space/offline", {}),
    ("POST", "space/projects/{pid}/mutate", {"baseRevision": 1, "patch": {"name": "x"}}),
    ("POST", "space/pull/wait?timeout=1", {}), ("POST", "space/pull/{reqid}/reply", {"ok": True}),
    ("POST", "space/media/request", {"origin": "{mid}", "projectId": "{pid}", "itemId": "file:item-0"}),
    ("POST", "space/transfers/{tid}/fail", {"error": "x"}), ("POST", "space/transfers/{tid}/complete", {}),
    ("POST", "space/marks", {"marks": {}, "removed": {"A-1": 9e9}, "files": {}, "kits": {}}),
    ("POST", "space/commands", {"id": "cmd_owner0001", "origin": "{mid}", "projectId": "{pid}", "recipe": {}}),
    ("POST", "space/commands/{cmd}/report", {"state": "failed"}),
    ("POST", "space/relay/{opub}/jobs/{jid}/files/01.jpg/complete", {}),
    ("POST", "space/relay/{opub}/jobs/{jid}", {"id": "{jid}", "images": ["01.jpg"]}),
    ("GET", "space/usage"), ("GET", "space/auth/apple/start?challenge=" + "c" * 43),
    ("POST", "space/auth/apple", {"idToken": "x.y.z", "nonce": "n" * 16}), ("POST", "space/auth/apple/callback", b"state=x"),
    ("POST", "space/auth/apple/exchange", {"ticket": "x", "verifier": "y"}), ("POST", "space/publishers", {"name": "x"}),
    ("POST", "space/publishers/{opub}/device", {}), ("DELETE", "space/publishers/{opub}"),
    ("DELETE", "space/members/{mid}"), ("DELETE", "space/members/{pmid}"), ("DELETE", "space/projects/{pid}"),
    ("DELETE", "space/transfers/{tid}"), ("DELETE", "space/commands/{cmd}"), ("DELETE", "space/relay/{opub}/jobs/{jid}"),
    # model_proxy.py
    ("GET", "model/openai/v1/models"), ("POST", "model/openai/v1/responses", {"model": "m", "input": "x"}),
    ("POST", "model/openai/oauth/token", {"x": 1}), ("POST", "model/openai/oauth/revoke", {"x": 1}),
    ("GET", "model/openai/jwks.json"), ("GET", "model/gateway/v1/models"),
    ("POST", "model/gateway/v1/responses", {"model": "m"}), ("POST", "model/gateway/v1/chat/completions", {"model": "m"}),
    ("DELETE", "me"),  # last: the stranger's own phone key is gone after it
]


def fill(v, ids):
    if isinstance(v, str):
        return v.format(**ids)
    if isinstance(v, dict):
        return {k: fill(x, ids) for k, x in v.items()}
    if isinstance(v, list):
        return [fill(x, ids) for x in v]
    return v


# ---------------------------------------------------------------- the owner's state, to compare before and after

def owner_state(ids, owner_pub, stranger_pub):
    files = {}
    skip = (os.path.join(data, "pubs", stranger_pub), os.path.join(data, "spaces", STRANGER_SPACE))
    for root, _, names in os.walk(data):
        if root.startswith(skip):
            continue
        for n in names:
            p = os.path.join(root, n)
            if n.startswith("registry.sqlite3") or n == "usage.json":
                continue
            files[os.path.relpath(p, data)] = hashlib.sha256(open(p, "rb").read()).hexdigest()
    rows = {}
    with sqlite3.connect(os.path.join(data, "registry.sqlite3")) as db:
        for table, where, arg in (("publishers", "id=?", owner_pub), ("devices", "publisher=?", owner_pub),
                                  ("pairings", "publisher=?", owner_pub), ("spaces", "id=?", ids["space"]),
                                  ("publisher_spaces", "space=?", ids["space"]), ("space_members", "space=?", ids["space"]),
                                  ("space_invites", "space=?", ids["space"]), ("space_projects", "space=?", ids["space"])):
            rows[table] = sorted(map(repr, db.execute(f"SELECT * FROM {table} WHERE {where}", (arg,))))
    seen = {}
    for name, (path, tok) in {"transfer": ("space/transfers/{tid}/status", ids["ph_tok"]),
                              "command": ("space/commands/{cmd}", ids["ph_tok"]),
                              "projects": ("space/projects", ids["ph_tok"]),
                              "job": ("jobs/{jid}", dev)}.items():
        st, raw = call("GET", path.format(**ids), tok)
        b = j(raw) or {}
        seen[name] = (st, json.dumps({k: v for k, v in b.items() if k not in ("updated", "now", "serverTime")}, sort_keys=True)
                      if isinstance(b, dict) else b)
    return files, rows, seen


try:
    # ------------------------------------------------------------ 0. the table covers the code
    words = route_words()
    covered = {x for r in ROUTES for x in re.split(r"[/?]", r[1])} | {"api"}
    missing = sorted(words - covered)
    ok("every route word in relay.py, space.py, model_proxy.py is in the table", not missing, missing)

    start()
    # ------------------------------------------------------------ 1. the owner's space, with one of everything
    st, r = call("POST", "space/enroll", wk, {"name": OWN + "的 Mac", "kind": "macmini", "deviceKey": "dk-owner-mac"})
    assert st == 200, (st, r)
    mac = j(r)
    st, r = call("POST", "space/enroll", dev, {"name": OWN + "的手机", "kind": "iphone", "deviceKey": "dk-owner-phone"})
    assert st == 200, (st, r)
    phone = j(r)
    ids = {"space": mac["space"]["id"], "mid": mac["member"]["id"], "pmid": phone["member"]["id"],
           "mac_tok": mac["token"], "ph_tok": phone["token"], "inst": os.urandom(16).hex()}
    assert call("POST", "space/heartbeat", ids["mac_tok"], {})[0] == 200
    ids["pid"] = "owner-project-0001"
    catalog = {"id": ids["pid"], "name": OWN + "的项目", "revision": 1, "items": [{"id": "file:item-0", "w": 9, "h": 9}],
               "collections": [], "drafts": []}
    st, r = call("PUT", f"space/projects/{ids['pid']}", ids["mac_tok"], gzip.compress(json.dumps(catalog, ensure_ascii=False).encode()),
                 {"Content-Type": "application/json", "Content-Encoding": "gzip"})
    assert st == 200, (st, r)
    OWNER_THUMB = jpg(b"OWNERTHUMB", 64)
    assert call("PUT", f"space/projects/{ids['pid']}/thumbs/0", ids["mac_tok"], pfpack([("file:item-0", OWNER_THUMB)]),
                {"Content-Type": "application/octet-stream"})[0] == 200
    OWNER_PIC = b"\x89PNG\r\n\x1a\nOWNERPIC" + os.urandom(64)
    ids["sha"] = hashlib.sha256(OWNER_PIC).hexdigest()
    assert call("PUT", f"space/markfiles/{ids['sha']}", ids["ph_tok"], OWNER_PIC)[0] == 200
    st, r = call("POST", "space/marks", ids["ph_tok"], {
        "marks": {"A-1": {"added": 1.0, "updated": 1.0, "saved": {"id": "x", "name": OWN + "的水印",
                                                                    "mark": {"sign": True, "source": {"kind": "image", "id": "p.png"}}}}},
        "removed": {}, "files": {"p.png": ids["sha"]}, "kits": {}})
    assert st == 200, (st, r)
    OWNER_ASSET = b"OWNERASSET" + os.urandom(64)
    ids["asha"] = hashlib.sha256(OWNER_ASSET).hexdigest()
    st, r = call("PUT", f"space/assets/{ids['asha']}", ids["ph_tok"], OWNER_ASSET, {"Content-Type": "application/octet-stream"})
    assert st == 200, (st, r)
    ids["cmd"] = "cmd_owner0001"
    st, r = call("POST", "space/commands", ids["ph_tok"], {"id": ids["cmd"], "origin": ids["mid"], "projectId": ids["pid"],
                                                             "jobId": "job-1", "targetPublisher": "p_x", "recipe": {"post": {"title": OWN}}})
    assert st == 200, (st, r)
    st, r = call("POST", "space/media/request", ids["ph_tok"], {"origin": ids["mid"], "projectId": ids["pid"], "itemId": "file:item-0"})
    assert st == 200, (st, r)
    ids["tid"] = j(r)["transferId"]
    st, r = call("POST", "space/pull/wait?timeout=2", ids["mac_tok"], {})
    reqs = (j(r) or {}).get("requests", [])
    ids["reqid"] = next(q["id"] for q in reqs if q["kind"] == "media")
    st, r = call("POST", "space/invites", ids["mac_tok"], {})
    assert st == 200, (st, r)
    ids["iid"] = j(r)["id"]
    st, r = call("POST", "pairings", wk, {})
    assert st == 200, (st, r)
    ids["prid"] = j(r)["id"]
    ids["jid"] = "ownerjob0001"
    OWNER_JPG = jpg(b"OWNERJPG", 2000)
    st, r = post_job(dev, ids["jid"], OWNER_JPG, OWN + "的稿")
    assert st == 200, (st, r)
    st, r = call("POST", "captions", dev, {"note": OWN, "platform": "xhs"})
    assert st == 200, (st, r)
    ids["cid"] = j(r)["id"]
    assert call("POST", "worker/heartbeat", wk, {"name": OWN + "发布机", "instance": "i1", "platforms": ["xhs"], "remoteLogin": "qr"})[0] == 200
    st, r = call("POST", "worker/login", dev, {"platform": "xhs", "method": "qr"})
    assert st == 200, (st, r)
    ids["lid"] = j(r)["id"]
    st, r = call("POST", "devices/local", wk, {"name": OWN + "的本机工具"})
    assert st == 200, (st, r)
    ids["did"] = j(r)["device"]["id"]
    with sqlite3.connect(os.path.join(data, "registry.sqlite3")) as db:
        ids["opub"] = owner_pub = db.execute("SELECT value FROM meta WHERE key='owner'").fetchone()[0]

    # ------------------------------------------------------------ 2. a stranger in a space of its own
    st, r = call("POST", "publishers", wk, {"name": "陌生人的 Mac"})
    assert st == 200, (st, r)
    s_wk, s_pub = j(r)["token"], j(r)["publisher"]["id"]
    with sqlite3.connect(os.path.join(data, "registry.sqlite3")) as db:
        db.execute("INSERT INTO spaces(id,name,created,lan_key) VALUES (?,?,?,?)",
                   (STRANGER_SPACE, "陌生人的设备", time.time(), os.urandom(32).hex()))
        db.execute("UPDATE publisher_spaces SET space=? WHERE publisher=?", (STRANGER_SPACE, s_pub))
    st, r = call("POST", "devices/local", s_wk, {"name": "陌生人的手机"})
    assert st == 200, (st, r)
    s_dev = j(r)["token"]
    st, r = call("POST", "space/enroll", s_dev, {"name": "陌生人的手机", "kind": "iphone", "deviceKey": "dk-s-phone"})
    assert st == 200 and j(r)["space"]["id"] == STRANGER_SPACE, (st, r)
    s_mem = j(r)["token"]

    # ------------------------------------------------------------ 4. the stranger's project with the owner's id
    st, r = call("PUT", f"space/projects/{ids['pid']}", s_mem, gzip.compress(json.dumps(dict(catalog, name="陌生人的项目")).encode()),
                 {"Content-Type": "application/json", "Content-Encoding": "gzip"})
    st_o, r_o = call("GET", "space/projects", ids["ph_tok"])
    owner_names = [p.get("name") for p in (j(r_o) or {}).get("projects", [])]
    st_s, r_s = call("GET", "space/projects", s_mem)
    stranger_names = [p.get("name") for p in (j(r_s) or {}).get("projects", [])]
    ok("same id: the stranger's project is its own", st == 200 and stranger_names == ["陌生人的项目"], (st, r, stranger_names))
    ok("same id: the owner's project is untouched", owner_names == [OWN + "的项目"], owner_names)
    st, r = call("GET", f"space/projects/{ids['pid']}", ids["ph_tok"])
    ok("same id: the owner's catalog is still the owner's", st == 200 and OWN.encode() in (gzip.decompress(r) if r[:2] == b"\x1f\x8b" else r),
       (st, r[:80]))

    # Gone again before the sweep, so that a read with the owner's id finds nothing of the stranger's either.
    call("DELETE", f"space/projects/{ids['pid']}", s_mem)

    # ------------------------------------------------------------ 3. the sweep
    before = owner_state(ids, owner_pub, s_pub)
    secrets_ = [OWN.encode(), json.dumps(OWN).encode()[1:-1], OWNER_THUMB, OWNER_PIC, OWNER_ASSET, OWNER_JPG]
    leaks, reads, hits = [], [], 0
    order = {"GET": 0, "HEAD": 0, "PUT": 1, "POST": 1, "DELETE": 2}
    for who, tok in (("none", None), ("member", s_mem), ("worker", s_wk), ("device", s_dev)):
        for route in sorted(ROUTES, key=lambda x: (order[x[0]], x[1] == "me")):
            method, path, body = route[0], fill(route[1], ids), fill(route[2], ids) if len(route) > 2 else None
            headers = {}
            if body == "catalog":
                body = gzip.compress(json.dumps(dict(catalog, name="陌生人的项目")).encode())
                headers = {"Content-Type": "application/json", "Content-Encoding": "gzip"}
            elif body == "bundle":
                body, headers = pfpack([("file:item-0", jpg(b"STRANGER", 32))]), {"Content-Type": "application/octet-stream"}
            elif isinstance(body, bytes):
                headers = {"Content-Type": "application/octet-stream"}
            st, raw = call(method, path, tok, body, headers, timeout=4)
            if method == "HEAD":  # what a HEAD says, as a GET that only asks
                raw = call("GET", path, tok, None, {"X-Check-Only": "1"}, timeout=4)[1]
            hits += 1
            if any(x in raw for x in secrets_):
                leaks.append((who, method, path, st))
            # A read of something of the owner's (an id in the path) never succeeds; only an answer that the stranger
            # has nothing of that name itself may (a check-only {"exists": false}, a post's uploaded parts: none).
            empty = j(raw) if isinstance(j(raw), dict) else {}
            if (method in ("GET", "HEAD") and "{" in route[1] and isinstance(st, int) and 200 <= st < 300
                    and empty.get("exists") is not False and empty.get("parts") != []):
                reads.append((who, method, path, st))
    after = owner_state(ids, owner_pub, s_pub)
    print(f"     ({hits} requests)")
    ok("sweep: no reply to a stranger carries the owner's names or files", not leaks, leaks)
    ok("sweep: no read of the owner's things answers a stranger", not reads, reads)
    ok("sweep: the owner's files are as they were", before[0] == after[0],
       sorted(set(before[0].items()) ^ set(after[0].items()))[:6])
    ok("sweep: the owner's rows are as they were", before[1] == after[1],
       {k: (before[1][k], after[1][k]) for k in before[1] if before[1][k] != after[1][k]})
    ok("sweep: the owner's transfer, command, projects and post are as they were", before[2] == after[2],
       {k: (before[2][k], after[2][k]) for k in before[2] if before[2][k] != after[2][k]})

    # fresh keys for the stranger (the sweep's DELETE me took its phone's)
    st, r = call("POST", "devices/local", s_wk, {"name": "陌生人的第二台手机"})
    s_dev = j(r)["token"]
    st, r = call("POST", "space/enroll", s_wk, {"name": "陌生人的 Mac", "kind": "macbook", "deviceKey": "dk-s-mac"})
    assert st == 200, (st, r)
    s_mac = j(r)["token"]

    # ------------------------------------------------------------ 5. deleting the owner's transfer
    st, r = call("DELETE", f"space/transfers/{ids['tid']}", s_mac)
    st2, r2 = call("GET", f"space/transfers/{ids['tid']}/status", ids["ph_tok"])
    ok("a stranger cannot delete the owner's transfer", st == 404 and st2 == 200 and (j(r2) or {}).get("state") == "waiting",
       (st, r, st2, r2))

    # ------------------------------------------------------------ 6. a gzip bomb (256 MB of zeros in ~250 KB)
    z = zlib.compressobj(9, zlib.DEFLATED, 31)
    bomb = b"".join(z.compress(bytes(1 << 20)) for _ in range(256)) + z.flush()
    pid_before = srv.pid
    st, r = call("PUT", "space/projects/stranger-bomb-01", s_mac, bomb,
                 {"Content-Type": "application/json", "Content-Encoding": "gzip"}, timeout=30)
    st2, r2 = call("GET", f"space/transfers/{ids['tid']}/status", ids["ph_tok"])
    ok("gzip bomb: refused as too large", st == 413, (st, r))
    ok("gzip bomb: the server stays up and the owner's transfer is still there",
       srv.poll() is None and srv.pid == pid_before and st2 == 200, (srv.poll(), st2))

    # ------------------------------------------------------------ 7. wrong invitation codes, by source
    def claim(src, n):
        return call("POST", "space/invites/claim", None, {"code": f"WRONG{n:03d}", "device": {"name": "x", "kind": "iphone"}},
                    {"CF-Connecting-IP": src})[0]
    first = [claim("203.0.113.7", n) for n in range(30)]
    ok("invites: 30 wrong codes from one source are each just wrong", first == [404] * 30, first)
    ok("invites: the 31st from that source is refused", claim("203.0.113.7", 30) == 429)
    ok("invites: another source is not", claim("203.0.113.8", 0) == 404)
    v6 = [claim("2001:db8:7:1::%x" % (n % 3 + 1), n) for n in range(30)]
    ok("invites: an IPv6 /64 counts as one source", v6 == [404] * 30 and claim("2001:db8:7:1::ff", 30) == 429, v6)

    # ------------------------------------------------------------ 8. waits at once
    def waits(n, path, tok, body, timeout):
        out = []
        ts = [threading.Thread(target=lambda: out.append(call("POST", path, tok, body, timeout=timeout)[0])) for _ in range(n)]
        for t in ts:
            t.start()
            time.sleep(0.15)
        for t in ts:
            t.join()
        return out
    got = waits(4, "space/pull/wait?timeout=3", s_mac, {}, 6)
    ok("a device keeps at most 3 pull waits at once", len(got) == 4 and got.count(429) == 1 and 429 not in got[1:], got)
    got = waits(3, "worker/login-wait", s_wk, {"instance": "i1"}, 2)
    ok("a 发布机 keeps at most 2 login waits at once", 429 in got, got)

    # ------------------------------------------------------------ 9. official: no install pages, no gateway route
    st, r = call("POST", "install", wk, b"x" * 64, {"Content-Type": "application/octet-stream"})
    st2, _ = call("GET", f"install/{ids['inst']}")
    ok("official: no install pages, even for the owner", st == 404 and st2 == 404, (st, r, st2))
    st, r = call("POST", "model/gateway/v1/responses", None, {"model": "m"}, {"Authorization": "Bearer key-1234567890"})
    ok("official: no gateway route", st == 404, (st, r))

    # ------------------------------------------------------------ 10. long-term storage per space (1 MB here)
    def markfile(tok, n):
        blob = os.urandom(n)
        return call("PUT", "space/markfiles/" + hashlib.sha256(blob).hexdigest(), tok, blob,
                    {"Content-Type": "application/octet-stream"})
    a, b = markfile(s_mac, 600 * 1000), markfile(s_mac, 600 * 1000)
    ok("storage: a space's long-term files stop at its limit, in Chinese",
       a[0] == 200 and chinese_refusal(b[0], b[1], 507, "space_storage_full"), (a, b))
    a, b = markfile(ids["mac_tok"], 600 * 1000), markfile(ids["mac_tok"], 600 * 1000)
    ok("storage: the owner's space has no such limit", a[0] == 200 and b[0] == 200, (a, b))

    # a post the stranger hands in before its month runs out, taken by its 发布机
    sjid = "strangerjob01"
    st, r = post_job(s_dev, sjid, jpg(b"S", 5000), "陌生人的稿")
    assert st == 200, (st, r)
    call("POST", "worker/claim", s_wk, {})
    stop()
    # The gzip bomb went through this server: it never held the 256 MB.
    peak = resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss / (1 if sys.platform == "darwin" else 1 / 1024)
    ok("gzip bomb: the server never held it (peak memory %.0f MB)" % (peak / 1e6), peak < 150e6, peak)

    # ------------------------------------------------------------ 11. past the month (1 GB here)
    month = datetime.now(timezone.utc).strftime("%Y-%m")

    def used(n):
        json.dump({"month": month, "bytes": {STRANGER_SPACE: n}}, open(os.path.join(data, "usage.json"), "w"))

    used(1.1e9)
    start(PUBFLOW_ACCOUNT_MONTH_GB="1")
    st, r = call("PUT", "jobs/strangerjob02/files/01.jpg", s_dev, jpg(b"S", 5000), {"Content-Type": "image/jpeg"})
    ok("month: a new upload is refused, in Chinese", chinese_refusal(st, r, 429, "quota_exceeded"), (st, r))
    st, r = call("POST", "space/commands", s_mac, {"id": "cmd_big00001", "origin": "m_x", "projectId": ids["pid"],
                                                     "recipe": {"pad": "x" * 100000}})
    ok("month: a big command is refused, in Chinese", chinese_refusal(st, r, 429, "quota_exceeded"), (st, r))
    st, r = call("POST", "space/heartbeat", s_mac, {})
    ok("month: a heartbeat still answers", st == 200, (st, r))
    st, r = call("GET", f"jobs/{sjid}/files/01.jpg", s_wk)
    ok("month: a post already handed in is still taken", st == 200, (st, r[:80]))
    st, r = call("PUT", "jobs/ownerjob0002/files/01.jpg", dev, jpg(b"O", 5000), {"Content-Type": "image/jpeg"})
    ok("month: the owner is not touched", st == 200, (st, r))
    stop()

    used(1.3e9)
    start(PUBFLOW_ACCOUNT_MONTH_GB="1")
    got = [call("GET", f"space/projects/{ids['pid']}", s_mac) for _ in range(3)]
    ok("month+20%: the project's catalog is refused every time, in Chinese",
       all(chinese_refusal(st, r, 429, "quota_exceeded") for st, r in got), got)
    st, r = call("GET", "space/marks", s_mac)
    ok("month+20%: the 水印 list is refused, in Chinese", chinese_refusal(st, r, 429, "quota_exceeded"), (st, r))
    st, r = call("POST", "model/openai/v1/responses", s_dev, {"model": "m", "input": "x"})
    ok("month+20%: the model route is refused, in Chinese", chinese_refusal(st, r, 429, "quota_exceeded"), (st, r))
    st, r = call("GET", f"jobs/{sjid}/files/01.jpg", s_wk)
    ok("month+20%: taking files stops too", chinese_refusal(st, r, 429, "quota_exceeded"), (st, r[:80]))
    st, r = call("GET", f"space/projects/{ids['pid']}", ids["ph_tok"])
    ok("month+20%: the owner is not touched", st == 200, st)
    stop()

    # ------------------------------------------------------------ 12. the disk's floor: long-term writes stop, posts go
    used(0)
    floor = shutil.disk_usage(data).free / 1e9 + 1
    start(PUBFLOW_DISK_FLOOR_GB=str(floor))
    a, b = markfile(s_mac, 1000), markfile(ids["mac_tok"], 1000)
    ok("disk floor: long-term files are refused for everyone, in Chinese",
       chinese_refusal(a[0], a[1], 507, "disk_full") and chinese_refusal(b[0], b[1], 507, "disk_full"), (a, b))
    st, r = call("PUT", "jobs/strangerjob03/files/01.jpg", s_dev, jpg(b"S", 5000), {"Content-Type": "image/jpeg"})
    ok("disk floor: a post's files still go up", st == 200, (st, r))
    stop()
    srv = None
except Exception as e:  # noqa: BLE001 - one line for whatever broke the run
    import traceback
    traceback.print_exc()
    ok("the run reached its end", False, repr(e))
finally:
    if srv and srv.poll() is None:
        stop()

print("ALL PASS" if not failed else f"{len(failed)} FAILED")
shutil.rmtree(tmp, ignore_errors=True)
sys.exit(1 if failed else 0)
