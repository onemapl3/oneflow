#!/usr/bin/env python3
"""A stranger opens a space of their own on the official relay by signing in with Apple, with the official numbers
(30 GB a month, 300 MB kept, 300 spaces).

Apple is played by this test (with fake_apple.py's key and signing): it makes an RSA key, serves its public half as
Apple's key list (a file:// URL) and signs the identity tokens Apple would. Sources are told apart by the header the
web server in front writes.

Run A (signing up open):
- The Mac signs in through the browser (start → Apple → callback → oneflow://auth?ticket → exchange): a wrong verifier,
  a ticket used twice, a callback replayed and a cancelled one get nothing.
- The Mac opens a 发布机 (asked again: the same 发布机, a new key). The iPad signs in with the same Apple account (the
  App's own sign-in): the same space; it opens a second 发布机. The phone signs in: the same space, and takes a 交稿钥匙
  for each 发布机 without pairing. It hands in an 18-picture post, the first 发布机 takes it and fetches the pictures:
  the month's use grows by about 61 MB.
- 300 MB kept: refused past it, in Chinese. Stopped by admin.py: every key of the space answers in Chinese; started
  again: they work. A 发布机 removed: its keys and the 交稿钥匙 for it stop. A device removed: its 交稿钥匙 stop.
- The space deleted: not a file, not a row of it is left, no key of it works; signing in again makes a new space whose
  month is not back at zero.
- 300 spaces: the 301st Apple account is refused in Chinese; one that has a space still signs in.
- Tokens Apple did not sign for us (another App, expired, forged, another nonce, unknown key, no signature, another
  issuer, a nonce used twice) are refused.
- The owner's space (devices, 发布机, paired phones, projects, files, rows) is as it was.
Run B: 3 new spaces a day from one network and 5 in all (set low here) are refused in Chinese with when to try again;
an account that has a space is not; 20 sign-ins a minute from one network. Signing up closed: an account with a space
signs in, a new one is told signing up is not open. Apple not set up: the routes are not there.

usage: python3 ops/tests/relay_signup_test.py <repo root>
"""
import gzip, hashlib, json, os, re, secrets, shutil, socket, sqlite3, subprocess, sys, tempfile, time
import urllib.error, urllib.parse, urllib.request

repo = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else os.path.join(os.path.dirname(__file__), "..", ".."))
RELAY = os.path.join(repo, "ops", "relay")
tmp = tempfile.mkdtemp(prefix="pf-signup-")
cred = os.path.join(tmp, "cred")
os.makedirs(cred)
wk, dev = "wk-owner-" + os.urandom(8).hex(), "dev-owner-" + os.urandom(8).hex()
json.dump({"worker": hashlib.sha256(wk.encode()).hexdigest(), "device": hashlib.sha256(dev.encode()).hexdigest()},
          open(os.path.join(cred, "tokens.json"), "w"))
with socket.socket() as s_:
    s_.bind(("127.0.0.1", 0))
    port = s_.getsockname()[1]
B = f"http://127.0.0.1:{port}/api/"
APP, WEB, PUBLIC = "test.oneflow.app", "test.oneflow.web", "https://relay.example.test"
APPLE = "https://appleid.apple.com"
srv = None
failed = []


def ok(name, cond, extra=""):
    shown = re.sub(r"(pf[sdw]_|ticket=)[A-Za-z0-9_-]+", r"\1…", repr(extra))[:500]  # no key in the output
    print(("PASS " if cond else "FAIL ") + name, "" if cond else shown, flush=True)
    if not cond:
        failed.append(name)


# ---------------------------------------------------------------- playing Apple

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from fake_apple import b64u, jwks, rsa_key, sign as sign_with  # noqa: E402

KEY, OTHER = rsa_key(), rsa_key()
keys_file = os.path.join(tmp, "apple-keys.json")
json.dump(jwks(KEY), open(keys_file, "w"))


def sign(claims, kid="k1", key=None, alg="RS256"):
    return sign_with(claims, key or KEY, kid, alg)


def claims(sub, aud, nonce, **more):
    t = int(time.time())
    return dict({"iss": APPLE, "aud": aud, "sub": sub, "iat": t, "exp": t + 600, "nonce": nonce}, **more)


# ---------------------------------------------------------------- the relay

class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *a, **k):
        return None


opener = urllib.request.build_opener(NoRedirect)


def call(method, path, tok=None, body=None, headers=None, src="198.51.100.1"):
    h = dict(headers or {}, **{"CF-Connecting-IP": src})
    if tok:
        h["Authorization"] = "Bearer " + tok
    if isinstance(body, dict):
        body = json.dumps(body, ensure_ascii=False).encode()
        h.setdefault("Content-Type", "application/json")
    req = urllib.request.Request(B + path, data=body, headers=h, method=method)
    try:
        with opener.open(req, timeout=60) as r:
            return r.status, r.read(), r.headers
    except urllib.error.HTTPError as e:
        return e.code, e.read(), e.headers


def j(raw):
    try:
        return json.loads(raw)
    except (ValueError, TypeError):
        return {}


def chinese(st, raw, status, code):
    b = j(raw)
    return st == status and b.get("code") == code and any("一" <= ch <= "鿿" for ch in b.get("error", ""))


def start(data, **env):
    global srv
    log = open(os.path.join(tmp, "relay.log"), "ab")
    base = dict(os.environ, PUBFLOW_RELAY_DATA=data, PUBFLOW_RELAY_PORT=str(port), CREDENTIALS_DIRECTORY=cred,
                PUBFLOW_OFFICIAL_RELAY="1", PUBFLOW_JANITOR_S="3600", PUBFLOW_PUBLIC_URL=PUBLIC,
                PUBFLOW_APPLE_KEYS_URL="file://" + keys_file)
    for k in ("PUBFLOW_APPLE_AUDIENCES", "PUBFLOW_APPLE_SERVICES_ID", "PUBFLOW_SIGNUPS", "PUBFLOW_TRAFFIC_FILE",
              "PUBFLOW_CLAIMS_PER_MINUTE", "PUBFLOW_SIGNUPS_PER_SOURCE_DAY", "PUBFLOW_SIGNUPS_PER_DAY", "PUBFLOW_SPACES_MAX"):
        base.pop(k, None)
    srv = subprocess.Popen([sys.executable, os.path.join(RELAY, "relay.py")], env=dict(base, **env), stdout=log, stderr=log)
    for _ in range(100):
        try:
            urllib.request.urlopen(B + "health", timeout=1)
            return
        except OSError:
            time.sleep(0.1)
    raise SystemExit("relay did not start: see " + os.path.join(tmp, "relay.log"))


def stop():
    srv.terminate()
    srv.wait()


def native(sub, name, kind, key, src="198.51.100.1", aud=APP, raw=None, **more):
    """The App's own Apple sign-in on iPhone and iPad: Apple puts the hash of the App's nonce in the token."""
    raw = raw or secrets.token_urlsafe(24)
    tok = sign(claims(sub, aud, hashlib.sha256(raw.encode()).hexdigest(), **more))
    return call("POST", "space/auth/apple", None, {"idToken": tok, "nonce": raw, "device": {"name": name, "kind": kind},
                                                    "deviceKey": key}, src=src)


def web_start(challenge, src="198.51.100.1"):
    st, raw, h = call("GET", "space/auth/apple/start?challenge=" + challenge, src=src)
    loc = h.get("Location") or ""
    return st, loc, {k: v[0] for k, v in urllib.parse.parse_qs(urllib.parse.urlsplit(loc).query).items()}


def web_callback(form, src="203.0.113.9"):
    st, raw, h = call("POST", "space/auth/apple/callback", None, urllib.parse.urlencode(form).encode(),
                      {"Content-Type": "application/x-www-form-urlencoded"}, src=src)
    return st, h.get("Location") or ""


def challenge_of(verifier):
    return b64u(hashlib.sha256(verifier.encode()).digest())


def admin(data, *args):
    out = subprocess.run([sys.executable, os.path.join(RELAY, "admin.py"), *args], capture_output=True, text=True,
                         env=dict(os.environ, PUBFLOW_RELAY_DATA=data, PUBFLOW_TRAFFIC_FILE=os.path.join(tmp, "none")))
    return out.returncode, out.stdout, out.stderr


def owner_state(data, space):
    files = {}
    for root, dirs, names in os.walk(data):
        rel = os.path.relpath(root, data)
        if rel == "pubs" or rel.startswith("pubs" + os.sep) or (rel.startswith("spaces" + os.sep) and
                                                                not rel.startswith(os.path.join("spaces", space))):
            continue
        for n in names:
            if n.startswith("registry.sqlite3") or n == "usage.json":
                continue
            p = os.path.join(root, n)
            files[os.path.relpath(p, data)] = hashlib.sha256(open(p, "rb").read()).hexdigest()
    rows = {}
    with sqlite3.connect(os.path.join(data, "registry.sqlite3")) as db:
        owner = db.execute("SELECT value FROM meta WHERE key='owner'").fetchone()[0]
        for table, where, arg in (("publishers", "id=?", owner), ("devices", "publisher=?", owner),
                                  ("spaces", "id=?", space), ("publisher_spaces", "space=?", space),
                                  ("space_members", "space=?", space), ("space_projects", "space=?", space)):
            rows[table] = sorted(map(repr, db.execute(f"SELECT * FROM {table} WHERE {where}", (arg,))))
    counts = next(json.loads(line) for line in admin(data, "spaces")[1].splitlines() if json.loads(line)["default"])
    return files, rows, {k: counts[k] for k in ("devices", "publishers", "phones", "projects")}


def gone(data, ids, tokens):
    """Files, rows and keys of a deleted space still found."""
    left = []
    for root, dirs, names in os.walk(data):
        for n in dirs + names:
            if any(i in n for i in ids):
                left.append(os.path.relpath(os.path.join(root, n), data))
    with sqlite3.connect(os.path.join(data, "registry.sqlite3")) as db:
        for table in ("spaces", "space_members", "publisher_spaces", "publishers", "devices", "pairings",
                      "space_invites", "space_projects", "space_accounts"):
            for row in db.execute(f"SELECT * FROM {table}"):
                if any(i in str(v) for v in tuple(row) for i in ids):
                    left.append((table, row[0]))
    for name, (method, path, tok) in tokens.items():
        st = call(method, path, tok, {} if method == "POST" else None)[0]
        if st not in (401, 403):
            left.append((name, st))
    return left


try:
    # ============================================================ Run A: the official numbers, signing up open
    data = os.path.join(tmp, "a")
    A = dict(PUBFLOW_APPLE_AUDIENCES=APP, PUBFLOW_APPLE_SERVICES_ID=WEB, PUBFLOW_SIGNUPS="open",
             PUBFLOW_ACCOUNT_MONTH_GB="30", PUBFLOW_SPACE_STORE_MB="300", PUBFLOW_CLAIMS_PER_MINUTE="1000")
    start(data, **A)

    # ------------------------------------------------------------ the owner's space, with a device of each kind and a project
    st, r, _ = call("POST", "space/enroll", wk, {"name": "主人的 Mac", "kind": "macmini", "deviceKey": "dk-owner-mac"})
    assert st == 200, (st, r)
    owner_space, owner_mac, owner_mid = j(r)["space"]["id"], j(r)["token"], j(r)["member"]["id"]
    assert call("POST", "space/enroll", dev, {"name": "主人的手机", "kind": "iphone", "deviceKey": "dk-owner-ph"})[0] == 200
    with sqlite3.connect(os.path.join(data, "registry.sqlite3")) as db:
        owner_pub = db.execute("SELECT value FROM meta WHERE key='owner'").fetchone()[0]
    cat = {"id": "owner-project-1", "name": "主人的项目", "revision": 1, "items": [], "collections": [], "drafts": []}
    st, r, _ = call("PUT", "space/projects/owner-project-1", owner_mac, gzip.compress(json.dumps(cat).encode()),
                    {"Content-Type": "application/json", "Content-Encoding": "gzip"})
    assert st == 200, (st, r)
    owner_before = owner_state(data, owner_space)
    print("     owner's space before:", owner_before[2])

    # ------------------------------------------------------------ the Mac: signing in in the browser
    SUB = "000123.stranger-a.0001"
    v1 = secrets.token_urlsafe(48)
    st, loc, q = web_start(challenge_of(v1))
    ok("Mac: start sends the browser to Apple, asking for no name and no email",
       st == 302 and loc.startswith(APPLE + "/auth/authorize?") and q.get("client_id") == WEB
       and q.get("redirect_uri") == PUBLIC + "/api/space/auth/apple/callback" and q.get("response_mode") == "form_post"
       and "scope" not in q and q.get("state") and q.get("nonce"), (st, loc))
    st, back = web_callback({"state": q["state"], "code": "c", "id_token": sign(claims(SUB, WEB, q["nonce"]))})
    ticket = urllib.parse.parse_qs(urllib.parse.urlsplit(back).query).get("ticket", [""])[0]
    ok("Mac: Apple's answer comes back to the App with a ticket", st == 302 and back.startswith("oneflow://auth?ticket=")
       and ticket, (st, back))
    st, back2 = web_callback({"state": q["state"], "code": "c", "id_token": sign(claims(SUB, WEB, q["nonce"]))})
    ok("Mac: the same answer twice gets nothing", st == 302 and back2 == "oneflow://auth?error=failed", back2)
    mac_dev = {"device": {"name": "陌生人的 MacBook", "kind": "macbook"}, "deviceKey": "dk-a-mac"}
    st, r, _ = call("POST", "space/auth/apple/exchange", None, dict(mac_dev, ticket=ticket, verifier=secrets.token_urlsafe(48)))
    st2, r2, _ = call("POST", "space/auth/apple/exchange", None, dict(mac_dev, ticket=ticket, verifier=v1))
    ok("Mac: a ticket with the wrong verifier gets no key, and is used up", chinese(st, r, 401, "apple_failed")
       and chinese(st2, r2, 401, "apple_failed"), (st, r, st2, r2))
    st, loc, q = web_start(challenge_of(v1))
    st, back = web_callback({"state": q["state"], "error": "user_cancelled_authorize"})
    ok("Mac: cancelled at Apple", back == "oneflow://auth?error=cancelled", back)
    st, loc, q = web_start(challenge_of(v1))
    st, back = web_callback({"state": q["state"], "code": "c", "id_token": sign(claims(SUB, APP, q["nonce"]))})
    ok("Mac: a token Apple made for another App does not sign in on the web", back == "oneflow://auth?error=failed", back)
    st, loc, q = web_start(challenge_of(v1))
    st, back = web_callback({"state": q["state"], "code": "c", "id_token": sign(claims(SUB, WEB, q["nonce"]))})
    ticket = urllib.parse.parse_qs(urllib.parse.urlsplit(back).query).get("ticket", [""])[0]
    st, r, _ = call("POST", "space/auth/apple/exchange", None, dict(mac_dev, ticket=ticket, verifier=v1))
    a_mac = j(r)
    ok("Mac: a new space, and a key for it", st == 200 and a_mac.get("created") is True and a_mac["token"].startswith("pfs_")
       and a_mac["space"]["id"] != owner_space and a_mac["member"]["kind"] == "macbook", (st, r))
    st2, r2, _ = call("POST", "space/auth/apple/exchange", None, dict(mac_dev, ticket=ticket, verifier=v1))
    ok("Mac: the ticket works once", chinese(st2, r2, 401, "apple_failed"), (st2, r2))
    SA, mac_tok = a_mac["space"]["id"], a_mac["token"]
    with sqlite3.connect(os.path.join(data, "registry.sqlite3")) as db:
        kept = [r_[0] for r_ in db.execute("SELECT subject FROM space_accounts")]
    ok("the Apple account is kept only as a keyed hash", kept and SUB not in json.dumps(kept), kept)

    # ------------------------------------------------------------ the Mac becomes a 发布机
    st, r, _ = call("POST", "space/publishers", mac_tok, {"name": "陌生人的 MacBook"})
    p1, pw1 = j(r).get("publisher", {}).get("id"), j(r).get("token", "")
    ok("Mac: opens a 发布机 in its space", st == 200 and pw1.startswith("pfw_") and p1, (st, r))
    st, r, _ = call("POST", "space/publishers", mac_tok, {"name": "陌生人的 MacBook"})
    ok("Mac: asked again, the same 发布机 with a new key", st == 200 and j(r)["publisher"]["id"] == p1, (st, r))
    old_pw1, pw1 = pw1, j(r)["token"]
    ok("Mac: the old 发布机 key stops", call("POST", "worker/heartbeat", old_pw1, {"name": "x"})[0] == 401
       and call("POST", "worker/heartbeat", pw1, {"name": "陌生人的 MacBook"})[0] == 200)

    # ------------------------------------------------------------ the iPad: the same Apple account, the App's own sign-in
    raw = secrets.token_urlsafe(24)
    st, r, _ = native(SUB, "陌生人的 iPad", "ipad", "dk-a-ipad", raw=raw)
    a_ipad = j(r)
    ok("iPad: the same Apple account comes into the same space", st == 200 and a_ipad["space"]["id"] == SA
       and a_ipad["created"] is False, (st, r))
    st, r, _ = native(SUB, "陌生人的 iPad", "ipad", "dk-a-ipad", raw=raw)
    ok("iPad: a nonce works once", chinese(st, r, 401, "apple_failed"), (st, r))
    ipad_tok = a_ipad["token"]
    st, r, _ = call("POST", "space/publishers", ipad_tok, {"name": "陌生人的 iPad"})
    p2, pw2 = j(r).get("publisher", {}).get("id"), j(r).get("token", "")
    ok("iPad: opens a second 发布机", st == 200 and p2 and p2 != p1, (st, r))

    # ------------------------------------------------------------ the phone: both 发布机, no pairing
    st, r, _ = native(SUB, "陌生人的 iPhone", "iphone", "dk-a-phone")
    a_ph = j(r)
    ok("phone: the same space", st == 200 and a_ph["space"]["id"] == SA, (st, r))
    ph_tok = a_ph["token"]
    st, r, _ = call("GET", "space/devices", ph_tok)
    pubs = {p["id"] for p in j(r).get("publishers", [])}
    kinds = sorted(d["kind"] for d in j(r).get("devices", []))
    ok("phone: sees the space's three devices and two 发布机", st == 200 and pubs == {p1, p2}
       and kinds == ["ipad", "iphone", "macbook"], (st, r))
    keys = {}
    for p in (p1, p2):
        st, r, _ = call("POST", f"space/publishers/{p}/device", ph_tok, {})
        keys[p] = j(r).get("token", "")
        st2, r2, _ = call("GET", "me", keys[p])
        ok(f"phone: takes a 交稿钥匙 for 发布机 {'一二'[p == p2]}", st == 200 and keys[p].startswith("pfd_")
           and st2 == 200 and j(r2)["publisher"]["id"] == p, (st, r, st2, r2))
    st, r, _ = call("POST", f"space/publishers/{p1}/device", ph_tok, {})
    old, keys[p1] = keys[p1], j(r)["token"]
    ok("phone: asked again, the old 交稿钥匙 stops", call("GET", "me", old)[0] == 401 and call("GET", "me", keys[p1])[0] == 200)
    ok("phone: no 交稿钥匙 for the owner's 发布机", call("POST", f"space/publishers/{owner_pub}/device", ph_tok, {})[0] == 404)

    # ------------------------------------------------------------ an 18-picture post, taken by the first 发布机
    st, r, _ = call("GET", "space/usage", ph_tok)
    u0 = j(r)
    ok("usage: the month, its line and what is kept", st == 200 and u0["limit"] == 30e9 and u0["storeLimit"] == 300e6
       and u0["paused"] is False and u0["resets"] > time.time(), u0)
    jid = "a18pictures01"
    pics = ["%02d.jpg" % i for i in range(1, 19)]
    for name in pics:
        st, r, _ = call("PUT", f"jobs/{jid}/files/{name}", keys[p1], b"\xff\xd8\xff\xe0" + os.urandom(1_700_000),
                        {"Content-Type": "image/jpeg"})
        assert st == 200, (name, st, r)
    st, r, _ = call("POST", f"jobs/{jid}", keys[p1], {"id": jid, "title": "十八张", "body": "b", "tags": [], "images": pics,
                                                       "platforms": {"xhs": {"count": 18, "mode": "images"}}, "confirm": True})
    assert st == 200, (st, r)
    st, r, _ = call("POST", "worker/claim", pw1, {})
    ok("the first 发布机 takes the post", st == 200 and j(r).get("id") == jid, (st, r))
    got = sum(len(call("GET", f"jobs/{jid}/files/{name}", pw1)[1]) for name in pics)
    st, r, _ = call("GET", "space/usage", mac_tok)
    u1 = j(r)
    grew = u1["used"] - u0["used"]
    print("     18 pictures: %.1f MB up, %.1f MB down, the month grew %.1f MB" % (18 * 1_700_004 / 1e6, got / 1e6, grew / 1e6))
    ok("the month grows by about 61 MB", got == 18 * 1_700_004 and 61.0e6 <= grew <= 62.0e6, grew)
    st, r, _ = call("GET", "space/devices", ipad_tok)
    ok("every device of the space counts to the same month", 0 <= j(r).get("quota", {}).get("used", -1) - u1["used"] < 50_000,
       (j(r).get("quota"), u1["used"]))

    # ------------------------------------------------------------ 300 MB kept
    stop()
    filler = os.path.join(data, "spaces", SA, "projects", "filler.bin")
    os.makedirs(os.path.dirname(filler), exist_ok=True)
    with open(filler, "wb") as f:
        f.truncate(299_700_000)  # what the space keeps already (sparse: the size is what counts)
    start(data, **A)
    blob = os.urandom(400_000)
    st, r, _ = call("PUT", "space/markfiles/" + hashlib.sha256(blob).hexdigest(), mac_tok, blob,
                    {"Content-Type": "application/octet-stream"})
    u = j(call("GET", "space/usage", mac_tok)[1])
    ok("300 MB kept: refused past it, in Chinese", chinese(st, r, 507, "space_storage_full") and u["stored"] >= 299.7e6, (st, r, u))
    os.remove(filler)
    stop()
    start(data, **A)
    st, r, _ = call("PUT", "space/markfiles/" + hashlib.sha256(blob).hexdigest(), mac_tok, blob,
                    {"Content-Type": "application/octet-stream"})
    ok("300 MB kept: room again once there is", st == 200, (st, r))

    # ------------------------------------------------------------ stopped by admin.py, and started again
    rc, out, err = admin(data, "disable", SA)
    tries = {"member": call("GET", "space/devices", mac_tok), "发布机": call("POST", "worker/heartbeat", pw1, {"name": "x"}),
             "交稿钥匙": call("GET", "me", keys[p1]), "sign-in": native(SUB, "陌生人的 iPhone", "iphone", "dk-a-phone")}
    ok("stopped: every key of the space, and signing in, answer in Chinese", rc == 0 and all(
        chinese(t[0], t[1], 403, "space_disabled") for t in tries.values()), {k: t[:2] for k, t in tries.items()})
    ok("stopped: the owner's space can't be", admin(data, "disable", owner_space)[0] != 0)
    rc, out, err = admin(data, "enable", SA)
    ok("started again: the keys work", rc == 0 and call("GET", "space/devices", mac_tok)[0] == 200
       and call("POST", "worker/heartbeat", pw1, {"name": "陌生人的 MacBook"})[0] == 200 and call("GET", "me", keys[p1])[0] == 200)

    # ------------------------------------------------------------ a 发布机 removed, a device removed
    st, r, _ = call("DELETE", f"space/publishers/{p2}", ph_tok)
    left = [call("POST", "worker/heartbeat", pw2, {"name": "x"})[0], call("GET", "me", keys[p2])[0]]
    ok("a 发布机 removed: its key and the 交稿钥匙 for it stop, its folder goes",
       st == 200 and left == [401, 401] and not os.path.exists(os.path.join(data, "pubs", p2)), (st, r, left))
    st, r, _ = call("GET", "space/devices", ph_tok)
    ok("a 发布机 removed: the space shows one", [p["id"] for p in j(r)["publishers"]] == [p1], r)
    st, r, _ = call("DELETE", f"space/members/{a_ph['member']['id']}", mac_tok)
    ok("a device removed: its key and its 交稿钥匙 stop", st == 200 and call("GET", "space/devices", ph_tok)[0] == 401
       and call("GET", "me", keys[p1])[0] == 401, (st, r))
    st, r, _ = native(SUB, "陌生人的 iPhone", "iphone", "dk-a-phone")
    ok("a device removed can sign in again", st == 200 and j(r)["space"]["id"] == SA, (st, r))
    ph_tok = j(r)["token"]
    st, r, _ = call("POST", f"space/publishers/{p1}/device", ph_tok, {})
    keys[p1] = j(r)["token"]
    ok("the owner's 发布机 and devices: a stranger can't remove them",
       call("DELETE", f"space/publishers/{owner_pub}", ph_tok)[0] == 404
       and call("DELETE", f"space/members/{owner_mid}", ph_tok)[0] == 404)
    jid2 = "a1picture0001"
    assert call("PUT", f"jobs/{jid2}/files/01.jpg", keys[p1], b"\xff\xd8" + os.urandom(5000), {"Content-Type": "image/jpeg"})[0] == 200
    blob2 = os.urandom(5000)
    assert call("PUT", "space/markfiles/" + hashlib.sha256(blob2).hexdigest(), mac_tok, blob2,
                {"Content-Type": "application/octet-stream"})[0] == 200
    members = [d["id"] for d in j(call("GET", "space/devices", mac_tok)[1])["devices"]]

    # ------------------------------------------------------------ the space deleted
    used_before = j(call("GET", "space/usage", mac_tok)[1])["used"]
    st, r, _ = call("DELETE", "space", ipad_tok)
    left = gone(data, [SA, p1, p2] + members, {
        "Mac": ("GET", "space/devices", mac_tok), "iPad": ("GET", "space/devices", ipad_tok),
        "phone": ("GET", "space/devices", ph_tok), "发布机": ("POST", "worker/heartbeat", pw1),
        "交稿钥匙": ("GET", "me", keys[p1])})
    ok("deleted: not a file, not a row of it is left, no key of it works", st == 200 and not left, (st, r, left))
    st, r, _ = call("DELETE", "space", owner_mac)
    ok("the owner's space can't be deleted this way", st == 403, (st, r))
    st, r, _ = native(SUB, "陌生人的 iPad", "ipad", "dk-a-ipad")
    again = j(r)
    u = j(call("GET", "space/usage", again.get("token"))[1])
    ok("deleted, then signed in again: a new space, the month not back at zero", st == 200 and again["created"] is True
       and again["space"]["id"] != SA and u["used"] >= used_before > 61e6, (st, r, u, used_before))

    # ------------------------------------------------------------ 300 spaces
    with sqlite3.connect(os.path.join(data, "registry.sqlite3")) as db:
        have = db.execute("SELECT COUNT(*) FROM space_accounts").fetchone()[0]
        for i in range(297 - have):  # spaces made on earlier days
            sid = "s_earlier%04d" % i
            db.execute("INSERT INTO spaces(id,name,created,lan_key) VALUES (?,?,?,?)", (sid, "我的设备", time.time() - 86400 * 3, "0" * 64))
            db.execute("INSERT INTO space_accounts VALUES ('apple',?,?,?)", (hashlib.sha256(sid.encode()).hexdigest(), sid, time.time()))
    made = [native("000123.filler.%d" % i, "iPhone", "iphone", "dk-f%d" % i, src="198.51.100.%d" % (20 + i))[0] for i in range(3)]
    st, r, _ = native("000123.the-301st", "iPhone", "iphone", "dk-301", src="198.51.100.40")
    ok("the 298th to the 300th space are made", made == [200, 200, 200], made)
    ok("the 301st Apple account is refused, in Chinese", chinese(st, r, 503, "signup_full"), (st, r))
    st, r, _ = native(SUB, "陌生人的 iPhone", "iphone", "dk-a-phone2")
    ok("full: an account that has a space still signs in", st == 200 and j(r)["space"]["id"] == again["space"]["id"], (st, r))
    summary = json.loads(admin(data, "summary")[1])
    ok("admin summary counts the spaces signed up against the line", summary["signedUp"] == 300 and summary["signUpLine"] == 300,
       {k: summary[k] for k in ("signedUp", "signUpLine", "spacesByOthers")})

    # ------------------------------------------------------------ tokens Apple did not sign for us
    def bad(name, **kw):
        raw = secrets.token_urlsafe(24)
        c = claims(SUB, APP, hashlib.sha256(raw.encode()).hexdigest())
        c.update(kw.pop("claims", {}))
        tok = kw.pop("token", None) or sign(c, **kw)
        st, r, _ = call("POST", "space/auth/apple", None, {"idToken": tok, "nonce": raw, "device": {"name": "x"}})
        ok("refused: " + name, chinese(st, r, 401, "apple_failed"), (st, r))
    t = int(time.time())
    bad("made for another App", claims={"aud": "com.example.other"})
    bad("expired", claims={"exp": t - 120, "iat": t - 900})
    bad("another issuer", claims={"iss": "https://example.com"})
    bad("another nonce", claims={"nonce": hashlib.sha256(b"something else").hexdigest()})
    bad("no account", claims={"sub": ""})
    bad("signed with another key", key=OTHER)
    bad("a key Apple does not have", kid="k9", key=OTHER)
    good = sign(claims(SUB, APP, "x"))
    h, b, s = good.split(".")
    forged = b64u(json.dumps(claims("000123.someone-else", APP, "x")).encode())
    bad("another account's name on a real signature", token=f"{h}.{forged}.{s}")
    bad("no signature", token=b64u(b'{"alg":"none","kid":"k1"}') + "." + b + ".")
    bad("a broken token", token="not.a.token")

    # ------------------------------------------------------------ the owner
    owner_after = owner_state(data, owner_space)
    print("     owner's space after: ", owner_after[2])
    ok("the owner's devices, 发布机, phones and projects are as they were", owner_before[2] == owner_after[2],
       (owner_before[2], owner_after[2]))
    ok("the owner's rows are as they were", owner_before[1] == owner_after[1],
       {k: (owner_before[1][k], owner_after[1][k]) for k in owner_before[1] if owner_before[1][k] != owner_after[1][k]})
    ok("the owner's files are as they were", owner_before[0] == owner_after[0],
       sorted(set(owner_before[0].items()) ^ set(owner_after[0].items()))[:6])
    stop()

    # ============================================================ Run B: how many new spaces, and switched off
    data = os.path.join(tmp, "b")
    Bv = dict(PUBFLOW_APPLE_AUDIENCES=APP, PUBFLOW_APPLE_SERVICES_ID=WEB, PUBFLOW_SIGNUPS="open",
              PUBFLOW_SIGNUPS_PER_SOURCE_DAY="3", PUBFLOW_SIGNUPS_PER_DAY="5")
    start(data, **Bv)
    x = [native("000777.x%d" % i, "iPhone", "iphone", "dk-x%d" % i, src="192.0.2.10")[:2] for i in range(4)]
    tomorrow = (int(time.time()) // 86400 + 1) * 86400
    ok("3 new spaces a day from one network, the 4th refused in Chinese with when to try again",
       [s for s, _ in x[:3]] == [200] * 3 and chinese(*x[3], 429, "signup_source_limit") and j(x[3][1]).get("resetAt") == tomorrow,
       [(s, r[:200]) for s, r in x])
    y = [native("000777.y%d" % i, "iPhone", "iphone", "dk-y%d" % i, src="192.0.2.20")[:2] for i in range(3)]
    ok("5 new spaces a day in all, the 6th refused in Chinese", [s for s, _ in y[:2]] == [200] * 2
       and chinese(*y[2], 429, "signup_day_limit"), [(s, r[:200]) for s, r in y])
    st, r, _ = native("000777.x0", "iPad", "ipad", "dk-x0-ipad", src="192.0.2.10")
    ok("limits: an account that has a space signs in", st == 200 and j(r)["created"] is False, (st, r))
    stop()
    start(data, **dict(Bv, PUBFLOW_CLAIMS_PER_MINUTE="5"))
    tries = [call("POST", "space/auth/apple", None, {"idToken": "x", "nonce": secrets.token_urlsafe(24)}, src="192.0.2.30")[0]
             for _ in range(21)]
    ok("20 sign-ins a minute from one network", tries[:20] == [401] * 20 and tries[20] == 429, tries)
    stop()
    start(data, PUBFLOW_APPLE_AUDIENCES=APP, PUBFLOW_APPLE_SERVICES_ID=WEB)
    st, r, _ = native("000777.x1", "iPhone", "iphone", "dk-x1-b", src="192.0.2.50")
    st2, r2, _ = native("000777.new", "iPhone", "iphone", "dk-new", src="192.0.2.51")
    ok("signing up closed: an account with a space signs in", st == 200 and j(r)["created"] is False, (st, r))
    ok("signing up closed: a new one is told so, in Chinese", chinese(st2, r2, 403, "signup_closed"), (st2, r2))
    stop()
    start(data)
    ok("Apple not set up: the routes are not there", native("000777.x1", "iPhone", "iphone", "dk")[0] == 404
       and web_start(challenge_of(secrets.token_urlsafe(48)))[0] == 404)
    stop()
finally:
    if srv and srv.poll() is None:
        stop()
    print("ALL PASS" if not failed else f"{len(failed)} FAILED", flush=True)
    if not failed:
        shutil.rmtree(tmp, ignore_errors=True)
    else:
        print("left for a look:", tmp)
    sys.exit(1 if failed else 0)
