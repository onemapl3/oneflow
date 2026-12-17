"""The official relay's limits: what one account (one person's devices, its
跨设备 space) moves through the relay in a month, both ways, and the whole machine's month on its network card.

- Under the account's month everything goes. Past it, nothing new goes up (a post's files, 跨设备 uploads), the refusal
  says why in Chinese; posts already handed in are still taken by the 发布机 until 20% more, then file downloads stop too.
- Another account is not touched. Status, heartbeats and other small JSON always answer.
- The count survives a restart and starts again with the month.
- traffic_guard.py counts the network card's month (across reboots, from the 发布机's first day, prorated), tells the
  relay, which stops taking uploads at 90%, and stops the web server at 98% until the month turns.

usage: python3 ops/tests/relay_limits_test.py <repo root>   (starts relay.py on 127.0.0.1:18095 with a temp data dir)
"""
import hashlib, importlib.util, json, os, sqlite3, subprocess, sys, tempfile, time, urllib.request, uuid
from datetime import datetime, timezone

repo = sys.argv[1]
tmp = tempfile.mkdtemp()
data, cred = os.path.join(tmp, "data"), os.path.join(tmp, "cred")
os.makedirs(cred)
traffic = os.path.join(tmp, "traffic.json")
dev, wk = "dev-" + uuid.uuid4().hex, "wk-" + uuid.uuid4().hex
json.dump({"device": hashlib.sha256(dev.encode()).hexdigest(), "worker": hashlib.sha256(wk.encode()).hexdigest()},
          open(os.path.join(cred, "tokens.json"), "w"))
MB = 1000 * 1000
env = dict(os.environ, PUBFLOW_RELAY_DATA=data, PUBFLOW_RELAY_PORT="18095", CREDENTIALS_DIRECTORY=cred,
           PUBFLOW_JANITOR_S="0.3", PUBFLOW_ACCOUNT_MONTH_GB="0.002", PUBFLOW_TRAFFIC_FILE=traffic)
B = "http://127.0.0.1:18095/api/"
srv = None
failed = []


def start():
    global srv
    srv = subprocess.Popen([sys.executable, os.path.join(repo, "ops/relay/relay.py")], env=env,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    for _ in range(50):
        try:
            urllib.request.urlopen(B + "health", timeout=1)
            return
        except OSError:
            time.sleep(0.1)


def stop():
    srv.terminate()
    srv.wait()


def call(method, path, tok, body=None, ctype=None):
    req = urllib.request.Request(B + path, method=method, data=body)
    req.add_header("Authorization", "Bearer " + tok)
    if ctype:
        req.add_header("Content-Type", ctype)
    try:
        with urllib.request.urlopen(req) as r:
            t = r.read()
            return r.status, (json.loads(t) if r.headers.get_content_type() == "application/json" and t else t)
    except urllib.error.HTTPError as e:
        t = e.read()
        try:
            return e.code, json.loads(t or b"null")
        except ValueError:
            return e.code, t


def ok(name, cond, extra=""):
    print(("PASS " if cond else "FAIL ") + name, "" if cond else repr(extra)[:300])
    if not cond:
        failed.append(name)


def chinese(r):
    """What the App shows: the reply's `error` when it has Chinese in it (RelayError.reason)."""
    e = isinstance(r, dict) and r.get("error") or ""
    return any("一" <= c <= "鿿" for c in e)


def jpg(n):
    return b"\xff\xd8" + os.urandom(n - 2)


def post(tok, size):
    """Upload one picture of `size` bytes and hand the post in; returns (job id, upload code, upload reply)."""
    jid = uuid.uuid4().hex[:16]
    code, r = call("PUT", f"jobs/{jid}/files/01.jpg", tok, jpg(size), "image/jpeg")
    if code == 200:
        m = {"id": jid, "title": "t", "body": "b", "tags": [], "images": ["01.jpg"],
             "platforms": {"xhs": {"count": 1, "mode": "images"}}, "confirm": True}
        c, r2 = call("POST", f"jobs/{jid}", tok, json.dumps(m).encode(), "application/json")
        assert c == 200, r2
    return jid, code, r


def mark(tok, size):
    """A 跨设备 upload: one 水印 file (PUT space/markfiles/<sha256>)."""
    blob = os.urandom(size)
    return call("PUT", "space/markfiles/" + hashlib.sha256(blob).hexdigest(), tok, blob, "application/octet-stream")


try:
    start()
    # A second account: a 发布机 of its own outside the owner's 跨设备 space, with its phone.
    code, made = call("POST", "publishers", wk, json.dumps({"name": "别人的 Mac"}).encode(), "application/json")
    assert code == 200, made
    wk2 = made["token"]
    with sqlite3.connect(os.path.join(data, "registry.sqlite3")) as db:
        db.execute("DELETE FROM publisher_spaces WHERE publisher=?", (made["publisher"]["id"],))
    code, d2 = call("POST", "devices/local", wk2, json.dumps({"name": "别人的手机"}).encode(), "application/json")
    assert code == 200, d2
    dev2 = d2["token"]

    # 1. Under the month (2 MB here): uploads, 跨设备 uploads and the 发布机 taking the files all go.
    j1, code, r = post(dev, 500 * 1000)
    ok("upload under the month goes", code == 200, r)
    call("POST", "worker/claim", wk)
    code, f = call("GET", f"jobs/{j1}/files/01.jpg", wk)
    ok("发布机 takes the files", code == 200 and len(f) == 500 * 1000, code)
    code, r = mark(dev, 300 * 1000)
    ok("跨设备 upload under the month goes", code == 200, r)
    j2, code, r = post(dev, 500 * 1000)
    ok("second post under the month goes", code == 200, r)
    # about 1.8 MB so far: this one still starts under the month and goes
    j3, code, r = post(dev, 300 * 1000)
    ok("a post started under the month goes", code == 200, r)

    # 2. Past the month: nothing new goes up, in Chinese; small requests still answer.
    j4, code, r = post(dev, 1000)
    ok("upload past the month refused", code == 429 and chinese(r), (code, r))
    ok("refusal says when it comes back", isinstance(r, dict) and "1 日" in r.get("error", ""), r)
    code, r = mark(dev, 1000)
    ok("跨设备 upload past the month refused", code == 429 and chinese(r), (code, r))
    code, r = call("GET", "worker", dev)
    ok("status still answers past the month", code == 200, code)
    code, r = call("GET", f"jobs/{j2}", dev)
    ok("a post's progress still answers", code == 200, code)

    # 3. Posts handed in are still taken, until 20% more (2.4 MB here); then file downloads stop too.
    call("POST", "worker/claim", wk)
    code, f = call("GET", f"jobs/{j2}/files/01.jpg", wk)
    ok("a post handed in is still taken past the month", code == 200, code)
    code, f = call("GET", f"jobs/{j2}/files/01.jpg", wk)
    ok("file downloads stop 20% past the month", code == 429 and chinese(f), (code, f))
    code, r = call("POST", "worker/heartbeat", wk, b"{}", "application/json")
    ok("heartbeat still answers then", code == 200, (code, r))

    # 4. Another account is not touched.
    j5, code, r = post(dev2, 500 * 1000)
    ok("another account still uploads", code == 200, (code, r))

    # 5. The count is kept across a restart, and starts again with the month.
    time.sleep(1)
    try:
        usage = json.load(open(os.path.join(data, "usage.json")))
    except (OSError, ValueError):
        usage = {}
    month = datetime.now(timezone.utc).strftime("%Y-%m")
    ok("usage written with this month", usage.get("month") == month and max(usage.get("bytes", {}).values() or [0]) > 2.4 * MB, usage)
    stop()
    start()
    _, code, r = post(dev, 1000)
    ok("past the month stays refused after a restart", code == 429, (code, r))
    stop()
    usage["month"] = "2000-01"
    json.dump(usage, open(os.path.join(data, "usage.json"), "w"))
    start()
    _, code, r = post(dev, 1000)
    ok("a new month starts again", code == 200, (code, r))

    # 6. The whole machine (traffic_guard.py's file): at 90% no account uploads, in Chinese; small requests answer.
    json.dump({"month": month, "used": 905, "allowance": 1000}, open(traffic, "w"))
    _, code, r = post(dev2, 1000)
    ok("machine at 90%: uploads refused", code == 429 and chinese(r), (code, r))
    code, r = call("GET", "worker", dev2)
    ok("machine at 90%: status answers", code == 200, code)
    code, f = call("GET", f"jobs/{j5}/files/01.jpg", wk2)
    ok("machine at 90%: posts handed in still taken", code == 200, code)
    json.dump({"month": month, "used": 500, "allowance": 1000}, open(traffic, "w"))
    _, code, r = post(dev2, 1000)
    ok("machine back under: uploads go", code == 200, (code, r))
    json.dump({"month": "2000-01", "used": 999, "allowance": 1000}, open(traffic, "w"))
    _, code, r = post(dev2, 1000)
    ok("an old month's file stops nothing", code == 200, (code, r))
finally:
    if srv:
        stop()

# 7. traffic_guard.py: the network card's month, across reboots, prorated from the first day; stops the web server
# at 98%, again if it comes back (a reboot) in the same month, and starts it again in the next month.
gdir = tempfile.mkdtemp()
netdev, boot, out, state = (os.path.join(gdir, n) for n in ("dev", "boot_id", "traffic.json", "state.json"))
bindir = os.path.join(gdir, "bin")
os.makedirs(bindir)
calls, caddy = os.path.join(gdir, "calls"), os.path.join(gdir, "caddy")
with open(os.path.join(bindir, "systemctl"), "w") as f:
    # A systemctl that remembers whether caddy runs.
    f.write(f'#!/bin/sh\necho "$@" >> {calls}\n'
            f'case "$1" in stop) echo inactive > {caddy};; start) echo active > {caddy};;\n'
            f'is-active) [ "$(cat {caddy} 2>/dev/null)" != inactive ];; esac\n')
os.chmod(os.path.join(bindir, "systemctl"), 0o755)


def card(rx, tx, more=""):
    with open(netdev, "w") as f:
        f.write("Inter-|   Receive |  Transmit\n face |bytes packets|bytes\n")
        f.write(f"    lo: 999999 1 0 0 0 0 0 0 999999 1 0 0 0 0 0 0\n")
        f.write(f"  ens5: {rx} 10 0 0 0 0 0 0 {tx} 10 0 0 0 0 0 0\n" + more)


def guard(when, boot_id="b1", **more):
    open(boot, "w").write(boot_id + "\n")
    genv = dict(os.environ, PATH=bindir + os.pathsep + os.environ["PATH"], PUBFLOW_NET_DEV=netdev,
                PUBFLOW_BOOT_ID=boot, PUBFLOW_TRAFFIC_FILE=out, PUBFLOW_TRAFFIC_STATE=state,
                PUBFLOW_ALLOWANCE_GB="0.001", PUBFLOW_SINCE="2026-12-17T00:00:00Z", PUBFLOW_GUARD_NOW=when, **more)
    subprocess.run([sys.executable, os.path.join(repo, "ops/relay/traffic_guard.py")], env=genv, check=True,
                   stdout=subprocess.DEVNULL)
    return json.load(open(out))


def ran():
    return open(calls).read().split("\n") if os.path.exists(calls) else []


try:
    card(100, 200)
    t = guard("2026-12-20T00:00:00Z")
    # December from the 17th: 15 of 31 days of 1 MB
    ok("guard: first month prorated", abs(t["allowance"] - 1e6 * 15 / 31) < 2, t)
    ok("guard: counts both ways from the start", t["used"] == 300 and t["month"] == "2026-12", t)
    card(1100, 1200)
    t = guard("2026-12-20T00:05:00Z")
    ok("guard: adds what went since", t["used"] == 2300, t)
    card(50, 50)
    t = guard("2026-12-21T00:00:00Z", "b2")
    ok("guard: a reboot keeps the month", t["used"] == 2400, t)
    card(50, 50 + int(1e6 * 15 / 31 * 0.98))
    t = guard("2026-12-21T00:05:00Z", "b2")
    ok("guard: stops the web server at 98%", t["stopped"] and "stop caddy" in ran(), (t, ran()))
    t = guard("2026-12-21T00:10:00Z", "b2")
    ok("guard: stops it once while it stays stopped", ran().count("stop caddy") == 1, ran())
    # The machine restarts: caddy comes up with it, the month is still past 98%.
    open(caddy, "w").write("active\n")
    card(50, 50 + int(1e6 * 15 / 31 * 0.98))
    t = guard("2026-12-21T00:15:00Z", "b3")
    ok("guard: after a reboot it stops the web server again", t["stopped"] and ran().count("stop caddy") == 2, (t, ran()))
    card(60, 60 + int(1e6 * 15 / 31 * 0.98))
    t = guard("2027-01-01T00:05:00Z", "b3")
    ok("guard: a new month starts the web server again", not t["stopped"] and "start caddy" in ran()
       and t["allowance"] == 1e6 and t["used"] == 20 and t["month"] == "2027-01", (t, ran()))
    # A machine shared with other services (a VPS running k3s too): only its card to the internet counts, not the
    # traffic between k3s's pods on its own bridges.
    os.remove(state)
    card(100, 200, "  cni0: 5000 1 0 0 0 0 0 0 7000 1 0 0 0 0 0 0\n")
    t = guard("2027-01-02T00:00:00Z", "b4", PUBFLOW_NET_CARDS="ens5")
    ok("guard: counts only the cards named", t["used"] == 300, t)
    # A provider that bills only what goes out: count the sent side alone.
    os.remove(state)
    card(100, 200)
    t = guard("2027-01-02T00:00:00Z", "b5", PUBFLOW_COUNT="out")
    ok("guard: PUBFLOW_COUNT=out counts only what was sent", t["used"] == 200, t)
except (subprocess.CalledProcessError, OSError, ValueError, KeyError) as e:
    ok("guard runs", False, repr(e))

print("ALL PASS" if not failed else f"{len(failed)} FAILED")
sys.exit(1 if failed else 0)
