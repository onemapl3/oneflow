#!/usr/bin/env python3
"""The official relay on this machine (official_local.py, Apple played by fake_apple.py), over real HTTP the way the
App goes:
- The Mac signs in in its browser window: start → fake Apple's page → the form it posts by itself → back to the App with
  oneflow://auth?ticket= → exchange: a new space.
- The iPhone signs in with the App's own sign-in (a token from POST /sign): the same space. The Mac again, and the App put
  back on the iPhone: still the same space.
- Another stranger (POST /subject): a space of their own.
- Neither stranger sees the owner's devices, 发布机 or project, nor the other's.
- The month made full (POST /fill): an upload is refused with quota_exceeded, a big one on its headers, before its body;
  the storage made full: a long-term write is refused with space_storage_full. The keys still work across the restart.
- Stopped: its relay, its ports, its folder and its info file are gone.

usage: python3 ops/tests/relay_official_local_test.py <repo root>
"""
import base64, gzip, hashlib, http.client, json, os, re, secrets, shutil, signal, socket, subprocess, sys, tempfile, time
import urllib.error, urllib.parse, urllib.request
from html.parser import HTMLParser

repo = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else os.path.join(os.path.dirname(__file__), "..", ".."))
APP, WEB = "test.oneflow.app", "test.oneflow.web"
SUB1, SUB2 = "000123.stranger-one.1217", "000456.stranger-two.1217"
tmp = tempfile.mkdtemp(prefix="pf-official-local-test-")
info_path = os.path.join(tmp, "info.json")
proc = None
failed = []


def ok(name, cond, extra=""):
    shown = re.sub(r"(pf[sdw]_|ticket=|eyJ)[A-Za-z0-9_.-]+", r"\1…", repr(extra))[:500]  # no key in the output
    print(("PASS " if cond else "FAIL ") + name, "" if cond else shown, flush=True)
    if not cond:
        failed.append(name)


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *a, **k):
        return None


opener = urllib.request.build_opener(NoRedirect)


def call(method, url, tok=None, body=None, headers=None):
    h = dict(headers or {})
    if tok:
        h["Authorization"] = "Bearer " + tok
    if isinstance(body, dict):
        body = json.dumps(body, ensure_ascii=False).encode()
        h.setdefault("Content-Type", "application/json")
    req = urllib.request.Request(url, data=body, headers=h, method=method)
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


class Form(HTMLParser):
    def __init__(self, page):
        super().__init__()
        self.action, self.method, self.fields, self.onload = None, None, {}, ""
        self.feed(page)

    def handle_starttag(self, tag, attrs):
        a = dict(attrs)
        if tag == "form":
            self.action, self.method = a.get("action"), (a.get("method") or "get").lower()
        elif tag == "input" and a.get("name"):
            self.fields[a["name"]] = a.get("value") or ""
        elif tag == "body":
            self.onload = a.get("onload") or ""


def web(name, kind, key):
    """The Mac's sign-in in a browser window, step by step as the window goes: what each step answered."""
    verifier = secrets.token_urlsafe(48)
    challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).rstrip(b"=").decode()
    s = {}
    st, _, h = call("GET", R + "space/auth/apple/start?challenge=" + challenge)
    s["start"] = st, h.get("Location") or ""
    to = s["start"][1]
    st, page, _ = call("GET", to) if to.startswith(A + "auth/authorize?") else (0, b"", {})
    form = s["page"] = Form(page.decode("utf-8", "replace"))
    s["pageStatus"] = st
    st, _, h = (call("POST", urllib.parse.urljoin(to, form.action), body=urllib.parse.urlencode(form.fields).encode(),
                     headers={"Content-Type": "application/x-www-form-urlencoded"}) if form.action else (0, b"", {}))
    s["back"] = st, h.get("Location") or ""
    ticket = urllib.parse.parse_qs(urllib.parse.urlsplit(s["back"][1]).query).get("ticket", [""])[0]
    st, r, _ = call("POST", R + "space/auth/apple/exchange", body={
        "ticket": ticket, "verifier": verifier, "device": {"name": name, "kind": kind}, "deviceKey": key})
    s["exchange"] = st, j(r)
    return s


def native(name, kind, key, aud=APP):
    """The App's own sign-in: Apple's token (from fake Apple's POST /sign) handed in with the App's nonce."""
    raw = secrets.token_urlsafe(24)
    st, r, _ = call("POST", A + "sign", body={"aud": aud, "nonce": hashlib.sha256(raw.encode()).hexdigest()})
    st2, r2, _ = call("POST", R + "space/auth/apple", body={"idToken": j(r).get("idToken", ""), "nonce": raw,
                                                             "device": {"name": name, "kind": kind}, "deviceKey": key})
    return st, st2, j(r2)


def sees(tok):
    """Every id and name a stranger's key lists: devices, 发布机, projects."""
    d = j(call("GET", R + "space/devices", tok)[1])
    p = j(call("GET", R + "space/projects", tok)[1])
    items = d.get("devices", []) + d.get("publishers", []) + p.get("projects", [])
    return {x["id"] for x in items}, [x["name"] for x in items], d, p


def listening(url):
    u = urllib.parse.urlsplit(url)
    try:
        socket.create_connection((u.hostname, u.port), timeout=2).close()
        return True
    except OSError:
        return False


try:
    log = open(os.path.join(tmp, "official_local.log"), "wb")
    proc = subprocess.Popen([sys.executable, os.path.join(repo, "ops", "tests", "official_local.py"), "--port", "0",
                             "--audiences", APP, "--services-id", WEB, "--sub", SUB1, "--info", info_path],
                            stdout=log, stderr=log)
    for _ in range(240):
        if os.path.exists(info_path) or proc.poll() is not None:
            break
        time.sleep(0.25)
    assert os.path.exists(info_path), "official_local.py did not get ready: see " + log.name
    info = json.load(open(info_path))
    R, A, C = info["relay"], info["apple"], info["control"]
    owner = info["owner"]
    owner_ids = {x["id"] for k in ("devices", "publishers", "projects") for x in owner[k]}
    ok("ready: the relay, fake Apple and the control on 127.0.0.1, the owner's space with devices, a 发布机 and a project",
       all(u.startswith("http://127.0.0.1:") for u in (R, A, C)) and call("GET", R + "health")[0] == 200
       and len(owner["devices"]) == 2 and len(owner["publishers"]) == 1 and len(owner["projects"]) == 1, info)

    # ------------------------------------------------------------ the Mac: in a browser window
    s = web("陌生人甲的 MacBook", "macbook", "dk-one-mac")
    ok("Mac: start sends the window to fake Apple", s["start"][0] == 302, s["start"])
    f = s["page"]
    ok("fake Apple's page posts state, code and id_token to the relay's callback by itself", s["pageStatus"] == 200
       and f.method == "post" and f.action == info["public"] + "/api/space/auth/apple/callback"
       and sorted(f.fields) == ["code", "id_token", "state"] and all(f.fields.values()) and "submit()" in f.onload,
       (s["pageStatus"], f.method, f.action, f.fields, f.onload))
    ok("the relay sends the window back to the App with a ticket", s["back"][0] == 302
       and re.fullmatch(r"oneflow://auth\?ticket=[A-Za-z0-9_-]{20,}", s["back"][1]), s["back"])
    st, mac = s["exchange"]
    ok("Mac: the ticket opens a new space", st == 200 and mac.get("created") is True
       and mac.get("token", "").startswith("pfs_") and mac["space"]["id"] != owner["space"], s["exchange"])
    S1, mac_tok = mac["space"]["id"], mac["token"]

    # ------------------------------------------------------------ the iPhone: the App's own sign-in
    st, st2, ph = native("陌生人甲的 iPhone", "iphone", "dk-one-phone")
    ok("iPhone: fake Apple signs a token, and it signs in to the same space", st == 200 and st2 == 200
       and ph["space"]["id"] == S1 and ph["created"] is False, (st, st2, ph))
    ph_tok = ph["token"]
    st, again = web("陌生人甲的 MacBook", "macbook", "dk-one-mac")["exchange"]
    ok("Mac signs in again: the same space, the same device", st == 200 and again["space"]["id"] == S1
       and again["created"] is False and again["member"]["id"] == mac["member"]["id"], (st, again))
    mac_tok = again["token"]
    st, st2, back = native("陌生人甲的 iPhone", "iphone", "dk-one-phone-reinstalled")
    ok("the App put back on the iPhone signs in to the same space", st2 == 200 and back["space"]["id"] == S1
       and back["created"] is False, (st2, back))
    ph_tok = back["token"]

    # ------------------------------------------------------------ what stranger one has: a 发布机, a 交稿钥匙, a project
    st, r, _ = call("POST", R + "space/publishers", mac_tok, {"name": "陌生人甲的 MacBook"})
    p1 = j(r).get("publisher", {}).get("id")
    st2, r2, _ = call("POST", R + f"space/publishers/{p1}/device", ph_tok, {})
    hand_in = j(r2).get("token", "")
    cat = {"id": "stranger-one-project", "name": "陌生人甲的项目", "revision": 1, "items": [], "collections": [], "drafts": []}
    st3, r3, _ = call("PUT", R + "space/projects/stranger-one-project", mac_tok, gzip.compress(json.dumps(cat).encode()),
                      {"Content-Type": "application/json", "Content-Encoding": "gzip"})
    ok("stranger one opens a 发布机, takes a 交稿钥匙 for it, shares a project", st == 200 and st2 == 200 and st3 == 200
       and hand_in.startswith("pfd_"), (st, r, st2, r2, st3, r3))

    # ------------------------------------------------------------ another stranger
    st, r, _ = call("POST", A + "subject", body={"sub": SUB2})
    st2, st3, two = native("陌生人乙的 iPad", "ipad", "dk-two-ipad")
    ok("another stranger signs in: a space of their own", st == 200 and st3 == 200 and two.get("created") is True
       and two["space"]["id"] not in (S1, owner["space"]), (st, r, st3, two))
    S2, two_tok = two["space"]["id"], two["token"]

    # ------------------------------------------------------------ nobody sees anybody else's
    ids1, names1, d1, p1s = sees(ph_tok)
    ok("stranger one lists devices, 发布机 and projects: its own, none of the owner's",
       not ids1 & owner_ids and not any("主人" in n for n in names1) and p1 in ids1 and "stranger-one-project" in ids1
       and sorted(d["kind"] for d in d1.get("devices", [])) == ["iphone", "iphone", "macbook"], (names1, d1, p1s))
    ids2, names2, d2, p2s = sees(two_tok)
    ok("stranger two lists devices, 发布机 and projects: only the iPad, none of the owner's or stranger one's",
       not ids2 & (owner_ids | ids1) and [d["name"] for d in d2.get("devices", [])] == ["陌生人乙的 iPad"]
       and not d2.get("publishers") and not p2s.get("projects"), (names2, d2, p2s))
    st, r, _ = call("GET", R + "me", hand_in)
    ok("stranger one's 交稿钥匙 names its own 发布机", st == 200 and j(r).get("publisher", {}).get("id") == p1, (st, r))
    st, r, _ = call("GET", R + "space/projects/" + owner["projects"][0]["id"], ph_tok)
    st2, r2, _ = call("GET", R + "space/projects/stranger-one-project", two_tok)
    ok("a stranger can't open the owner's project, nor the other stranger's", st == 404 and st2 == 404, (st, r, st2, r2))

    # ------------------------------------------------------------ the month full: uploads refused at once
    st, r, _ = call("POST", C + "fill", body={"sub": SUB1, "month": True})
    ok("control: stranger one's month made full", st == 200 and j(r).get("space") == S1 and j(r).get("month") >= 30e9, (st, r))
    st, r, _ = call("GET", R + "space/usage", ph_tok)
    ok("stranger one's keys still work after it, and the space says its month is full", st == 200
       and j(r).get("paused") is True and j(r)["used"] >= j(r)["limit"] == 30e9, (st, r))
    st, r, _ = call("PUT", R + "jobs/fullmonth0001/files/01.jpg", hand_in, b"\xff\xd8\xff\xe0" + os.urandom(5000),
                    {"Content-Type": "image/jpeg"})
    ok("month full: a picture for a post is refused, in Chinese (quota_exceeded)", chinese(st, r, 429, "quota_exceeded"), (st, r))
    u = urllib.parse.urlsplit(R)
    conn = http.client.HTTPConnection(u.hostname, u.port, timeout=5)
    t0 = time.time()
    try:
        conn.putrequest("PUT", u.path + "jobs/fullmonth0002/files/video.mp4")
        for k, v in (("Authorization", "Bearer " + hand_in), ("Content-Type", "video/mp4"), ("Content-Length", "200000000")):
            conn.putheader(k, v)
        conn.endheaders()  # the headers only: a 200 MB video whose body is never sent
        resp = conn.getresponse()
        st, r = resp.status, resp.read()
    except OSError as e:
        st, r = 0, repr(e).encode()
    finally:
        conn.close()
    took = time.time() - t0
    ok("month full: a 200 MB video is refused on its headers, before any of it is sent (%.2fs)" % took,
       chinese(st, r, 429, "quota_exceeded") and took < 3, (st, r, took))
    st, r, _ = call("GET", R + "space/usage", two_tok)
    ok("stranger two's month is not touched", st == 200 and j(r).get("paused") is False, (st, r))

    # ------------------------------------------------------------ the storage full
    st, r, _ = call("POST", C + "fill", body={"sub": SUB2, "store": True})
    ok("control: stranger two's storage made full", st == 200 and j(r).get("space") == S2 and j(r).get("store") >= 300e6, (st, r))
    blob = os.urandom(4000)
    st, r, _ = call("PUT", R + "space/markfiles/" + hashlib.sha256(blob).hexdigest(), two_tok, blob,
                    {"Content-Type": "application/octet-stream"})
    ok("storage full: a long-term write is refused, in Chinese (space_storage_full)", chinese(st, r, 507, "space_storage_full"),
       (st, r))
    st, r, _ = call("POST", C + "fill", body={"sub": SUB2, "store": False})
    st2, r2, _ = call("PUT", R + "space/markfiles/" + hashlib.sha256(blob).hexdigest(), two_tok, blob,
                      {"Content-Type": "application/octet-stream"})
    ok("control: emptied again, the write goes in", st == 200 and j(r).get("store") == 0 and st2 == 200, (st, r, st2, r2))
    st, r, _ = call("POST", C + "fill", body={"space": owner["space"]})
    st2, r2, _ = call("POST", C + "fill", body={"sub": "000999.nobody.1217"})
    ok("control: the owner's space has no limits to fill, and an account with no space is said so", st == 400 and st2 == 404,
       (st, r, st2, r2))

    # ------------------------------------------------------------ stopped: nothing of it left
    info = j(call("GET", C)[1])
    proc.send_signal(signal.SIGTERM)
    code = proc.wait(30)
    try:
        os.kill(info["relayPid"], 0)
        relay_left = True
    except ProcessLookupError:
        relay_left = False
    ok("stopped: its relay, ports, folder and info file are gone", code == 0 and not relay_left
       and not any(listening(x) for x in (R, A, C)) and not os.path.exists(info["dir"]) and not os.path.exists(info_path),
       (code, relay_left, [listening(x) for x in (R, A, C)], os.path.exists(info["dir"]), os.path.exists(info_path)))
except Exception as e:
    ok("ran to the end", False, e)
finally:
    if proc and proc.poll() is None:
        proc.terminate()
        proc.wait(30)
    print("ALL PASS" if not failed else f"{len(failed)} FAILED", flush=True)
    if not failed:
        shutil.rmtree(tmp, ignore_errors=True)
    else:
        print("left for a look:", tmp)
    sys.exit(1 if failed else 0)
