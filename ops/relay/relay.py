#!/usr/bin/env python3
"""PubFlow relay: the phone drops publish jobs here, the Mac picks them up.

Standard library only. tokens.json identifies the original publisher and legacy phone.
registry.sqlite3 scopes paired devices and workers by their credential hashes.
"""
import base64
import errno
import hashlib
import hmac
import html as htmllib
import importlib.util
import ipaddress
import json
import sqlite3
import tempfile
from collections import deque
import os
import re
import secrets
import shutil
import signal
import socket
import ssl
import subprocess
import sys
import threading
import time
import urllib.parse
import uuid
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

DATA = os.environ.get("PUBFLOW_RELAY_DATA", "/var/lib/pubflow-relay")
PORT = int(os.environ.get("PUBFLOW_RELAY_PORT", "8091"))
LAN_PORT = os.environ.get("PUBFLOW_RELAY_LAN_PORT")
LAN_WHOLE_FILES = os.environ.get("PUBFLOW_RELAY_LAN_WHOLE_FILES") == "1"
TLS_CERT = os.environ.get("PUBFLOW_RELAY_TLS_CERT")
TLS_KEY = os.environ.get("PUBFLOW_RELAY_TLS_KEY")
CRED = os.environ.get("CREDENTIALS_DIRECTORY", "/etc/pubflow-relay")
INSTALL = os.path.join(DATA, "install")
PUBLIC = os.environ.get("PUBFLOW_PUBLIC_URL", f"http://127.0.0.1:{PORT}").rstrip("/")

MAX_FILE = 30 * 1024 * 1024
MAX_JSON = 256 * 1024
ID_RE = re.compile(r"^[a-z0-9-]{8,64}$")
FILE_RE = re.compile(r"^\d{2}\.jpg$")
VIDEO = "video.mp4"
MAX_VIDEO = 200 * 1024 * 1024
PART_BYTES = 32 * 1024 * 1024
MAX_PART = 64 * 1024 * 1024
MAX_VIDEO_TOTAL = 4 * 1024 ** 3
DISK_RESERVE = 1024 ** 3
COVER = "cover.jpg"
# Live Photos: NN.mov is the video paired with NN.jpg (a few seconds; iPhone writes QuickTime).
LIVE_RE = re.compile(r"^\d{2}\.mov$")
MUSIC = "music.m4a"
ALBUM_PLATFORMS = {"xhs"}
# What an iPad or iPhone 发布机 says it publishes ("can" in its heartbeat), passed on to phones in GET worker.
DEVICE_CAN = ("mo:images", "xhs:live", "xhs:album")
MAX_LIVE = 40 * 1024 * 1024
MAX_LIVE_IMAGES = 18  # 小红书 takes at most 18 images in one note
PLATFORMS = {"xhs", "dy", "mo", "sph", "bili", "x", "wx"}
MAX_IMAGES = {"xhs": 18, "dy": 35, "mo": 9, "sph": 0, "bili": 9, "x": 20, "wx": 20}
ARTICLE_PLATFORMS = {"x", "wx"}
MAX_ARTICLE_BLOCKS = 200
MAX_ARTICLE_TEXT = 60000
# Who can see the post. "private" is 仅自己可见 / 私密 (used for test posts), "friends" is 好友 / 互关好友.
VISIBILITY = {"public", "private", "friends"}
VIDEO_PLATFORMS = {"dy", "xhs", "sph", "bili"}
# Platforms that take nothing but a video (视频号 through 视频号助手 on the Mac).
VIDEO_ONLY = {"sph"}
LIVE_PLATFORMS = {"xhs", "mo"}
FINAL = {"done", "failed", "cancelled"}
FILES_AFTER_DONE = 30 * 60        # every platform has its result, or it was taken back
FILES_AFTER_FAILED = 86400        # some platform did not go out
UNCLAIMED_LIMIT = 2 * 86400       # due and never taken by its 发布机 (online, or it would have failed after 30 minutes)
UPLOAD_LIMIT = 12 * 3600          # files that went up and were never handed in, from the last one
STATUS_KEPT = 30 * 86400          # what became of a job
SCHEDULE_AHEAD = 7 * 86400        # how far ahead a post can be set, so files are not kept here for long
LOCK = threading.Lock()
# Part bodies stream independently. Only their atomic installs wait for a merge of the same job.
PARTS_READY = threading.Condition(LOCK)
ASSEMBLING = set()
# One-time app installs (iOS over-the-air): random 128-bit link, one day, a few downloads.
MAX_IPA = 300 * 1024 * 1024
INSTALL_TTL = 24 * 3600
INSTALL_MAX_DOWNLOADS = 5
INSTALL_RE = re.compile(r"^[0-9a-f]{32}$")
# A relay's month, for one open to anyone (the official relay): its hosting plan counts what goes in and out against a
# monthly allowance and bills what goes out past it. Each account (one person's devices:
# their 跨设备 space, or a 发布机 in none) may move this much a month, both ways. Past it nothing new goes up; posts
# already handed in are still taken until DOWNLOAD_GRACE times it. Unset (every other relay), nothing is counted.
ACCOUNT_MONTH = float(os.environ.get("PUBFLOW_ACCOUNT_MONTH_GB") or 0) * 1e9
DOWNLOAD_GRACE = 1.2
# The whole machine's month as traffic_guard.py counts it on the network card: past MACHINE_UPLOADS of it no account
# sends anything new (the guard itself stops the web server at 98%).
TRAFFIC_FILE = os.environ.get("PUBFLOW_TRAFFIC_FILE")
MACHINE_UPLOADS = 0.9
# Past the month a request carrying more than this counts as moving a file even on a route that moves none (a command, a
# mutation, a heartbeat with avatars): a status, a claim or a small command is a few KB.
SMALL_BODY = 64 * 1024
# The official relay (open to anyone with the App): no install pages, and model_proxy.py counts a whole space as one
# caller. Everywhere else unset.
OFFICIAL = os.environ.get("PUBFLOW_OFFICIAL_RELAY") == "1"
# Codes asked for (pairing, invitation) per source a minute. The tests raise it to reach the wrong-code lockout quickly.
CLAIMS_PER_MINUTE = int(os.environ.get("PUBFLOW_CLAIMS_PER_MINUTE") or 5)
# A 发布机's 「登录」 listeners at once (one per instance it runs, normally one).
LOGIN_WAITS_PER_PUBLISHER = 2
LOGIN_WAITS = {}
INSTALL_PAGE = """<!doctype html><html lang="zh"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1"><title>安装 PubFlow</title>
<style>body{font:17px -apple-system,system-ui,sans-serif;background:#161412;color:#f2eee6;margin:0;min-height:100vh;
display:grid;place-items:center;text-align:center}h1{font-size:30px;margin:0 0 6px}.v{color:#8a857d;font-size:14px}
a{display:inline-block;margin:26px 0 18px;padding:15px 44px;border-radius:16px;background:#f2aa4c;color:#2a1f12;
font-weight:700;text-decoration:none}p{color:#8a857d;font-size:14px;line-height:1.7;max-width:300px;margin:0 auto}</style>
</head><body><div><h1>PubFlow</h1><div class="v">VERSION</div><a href="LINK">安装</a>
<p>请在 Safari 里打开这个页面。点「安装」后回到主屏幕，等图标装完再打开。这个链接一天后失效。</p></div></body></html>"""
INSTALL_MANIFEST = """<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>items</key><array><dict>
<key>assets</key><array><dict><key>kind</key><string>software-package</string><key>url</key><string>IPA</string></dict></array>
<key>metadata</key><dict><key>bundle-identifier</key><string>BUNDLE</string><key>bundle-version</key><string>VERSION</string>
<key>kind</key><string>software</string><key>title</key><string>TITLE</string></dict>
</dict></array></dict></plist>"""

if LAN_PORT is not None:
    files = {"PUBFLOW_RELAY_TLS_CERT": TLS_CERT, "PUBFLOW_RELAY_TLS_KEY": TLS_KEY}
    missing = [setting for setting, path in files.items() if not path]
    if missing:
        raise SystemExit("PUBFLOW_RELAY_LAN_PORT requires " + ", ".join(missing))
    for setting, path in files.items():
        if not os.path.isfile(path):
            raise SystemExit(f"{setting}: file not found: {path}")




def now():
    return datetime.now(timezone.utc).isoformat(timespec="seconds")


def read_json(path, default=None):
    try:
        with open(path, encoding="utf-8") as f:
            return json.load(f)
    except (OSError, ValueError):
        return default


def write_json(path, value, *, private=False):
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        if private:
            os.fchmod(f.fileno(), 0o600)
        json.dump(value, f, ensure_ascii=False)
    os.replace(tmp, path)


def digest(value):
    return hashlib.sha256(value.encode()).hexdigest()


def source_key(ip):
    """Who is asking, for counting: an IPv4 address, or an IPv6 address's /64 (one home or phone gets a whole one)."""
    try:
        a = ipaddress.ip_address(ip)
    except ValueError:
        return ip
    if a.version == 6 and a.ipv4_mapped:
        return str(a.ipv4_mapped)
    if a.version == 6:
        return str(ipaddress.IPv6Network((int(a) >> 64 << 64, 64)))
    return str(a)


def this_month(t=None):
    return (t or datetime.now(timezone.utc)).strftime("%Y-%m")


class Usage:
    """What each account moved through here this month (ACCOUNT_MONTH), kept in usage.json by the janitor."""

    def __init__(self):
        self.lock = threading.Lock()
        self.month, self.bytes, self.dirty = this_month(), {}, False

    def path(self):
        return os.path.join(DATA, "usage.json")

    def load(self):
        v = read_json(self.path(), {}) or {}
        if v.get("month") == self.month and isinstance(v.get("bytes"), dict):
            self.bytes = v["bytes"]

    def _turn(self):
        if this_month() != self.month:
            self.month, self.bytes, self.dirty = this_month(), {}, True

    def add(self, account, n):
        with self.lock:
            self._turn()
            self.bytes[account] = self.bytes.get(account, 0) + n
            self.dirty = True

    def of(self, account):
        with self.lock:
            self._turn()
            return self.bytes.get(account, 0)

    def save(self):
        with self.lock:
            if not self.dirty:
                return
            v, self.dirty = {"month": self.month, "bytes": dict(self.bytes)}, False
        write_json(self.path(), v)


USAGE = Usage()
space_hub = None  # space.py's SpaceHub, loaded at start (none when relay.py is imported by a test)


class Counted:
    """A connection's stream that counts the bytes through it (what an account moves, headers and all)."""

    def __init__(self, f):
        self.f, self.n = f, 0

    def read(self, *a):
        b = self.f.read(*a)
        self.n += len(b)
        return b

    def readline(self, *a):
        b = self.f.readline(*a)
        self.n += len(b)
        return b

    def write(self, b):
        self.n += len(b)
        return self.f.write(b)

    def __getattr__(self, name):
        return getattr(self.f, name)


def certificate_pin(path):
    with open(path, "rb") as f:
        cert = re.search(b"-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----", f.read(), re.S)
    if not cert:
        raise ValueError("No PEM certificate in PUBFLOW_RELAY_TLS_CERT")
    der = ssl.PEM_cert_to_DER_cert(cert[0].decode("ascii"))
    return base64.urlsafe_b64encode(hashlib.sha256(der).digest()).decode("ascii").rstrip("=")


def pairing_check(code, pin):
    if not pin:
        return "%04d" % secrets.randbelow(10000)
    mac = hmac.new(code.encode(), b"oneflow-pair-check-v1:" + pin.encode(), hashlib.sha256)
    return "%04d" % (int.from_bytes(mac.digest()[:4], "big") % 10000)


CODE_ALPHABET = "23456789ABCDEFGHJKMNPQRSTUVWXYZ"


def code_commitment(head, pin):
    """The last 4 letters of a code made by a relay with a certificate: they bind the first 4 to that certificate, so
    the phone checks the certificate it reached against the code typed before sending any of it (docs/v2/NO-VPS.md;
    a code typed must never reach a 发布机 that only says it is the one found)."""
    n = int.from_bytes(hmac.new(head.encode(), b"oneflow-pair-code-v1:" + pin.encode(), hashlib.sha256).digest()[:8], "big")
    out = []
    for _ in range(4):
        n, i = divmod(n, len(CODE_ALPHABET))
        out.append(CODE_ALPHABET[i])
    return "".join(out)


def new_id(prefix):
    return prefix + secrets.token_hex(8)


def browser_attention(value):
    if value in ("permission_prompt", "browser_in_use"):
        return value
    if isinstance(value, str) and re.fullmatch(r"permission_prompt:[^\x00-\x1f\x7f]{1,80}", value):
        return value
    return None


def label(value, default="", limit=40):
    if not isinstance(value, str):
        return default
    return "".join(ch for ch in value if ch.isprintable()).strip()[:limit] or default


# A worker that does not list its platforms is taken to have what 发布机 had before 哔哩哔哩 (X and 公众号 included).
LEGACY_MAC_PLATFORMS = ("xhs", "dy", "sph", "x", "wx")
MAC_PLATFORMS = LEGACY_MAC_PLATFORMS + ("bili",)


def clean_doing(value):
    """What the 发布机 says it is doing: a step, whose job, dry or not. Anything else it sends is dropped."""
    if not isinstance(value, dict) or value.get("step") not in ("fetch", "run", "caption", "login"):
        return None
    out = {"step": value["step"]}
    job = value.get("job")
    if isinstance(job, str) and ID_RE.match(job):
        out["job"] = job
    if value.get("dry") is True:
        out["dry"] = True
    if value.get("platform") in PLATFORMS:
        out["platform"] = value["platform"]
    pct = value.get("percent")
    if type(pct) is int and 0 <= pct <= 100:
        out["percent"] = pct
    return out
DEVICE_PLATFORMS = ("mo", "xhs")
LOGIN_CHANGED = threading.Condition(LOCK)
LOGIN_TTL = float(os.environ.get("PUBFLOW_LOGIN_TTL_S", "600"))
LOGIN_SESSIONS = {}  # per publisher, newest last; QR bytes live only in memory
ACTIVE_LOGIN = ("starting", "qr", "device")
LOGIN_SITES = ("xhs", "dy", "bili", "sph", "wx", "x")
LOGIN_NAMES = {"xhs": "小红书", "dy": "抖音", "bili": "哔哩哔哩", "sph": "视频号", "wx": "公众号", "x": "X"}
QR_ONLY = "这台发布机只支持扫码登录"


def decode_image(value, limit):
    if not isinstance(value, str) or len(value) > 4 * ((limit + 2) // 3):
        return b""
    try:
        data = base64.b64decode(value, validate=True)
    except ValueError:
        return b""
    return data if len(data) <= limit else b""


# A code to scan, as the 发布机 cut it from the platform's page (`update`): a PNG of a few KB, never the whole page.
SCAN_LIMIT = 160 * 1024


def scan_file(jobs, jid, plat):
    return os.path.join(jobs, jid, f"scan-{plat}.png")


def write_scan(jobs, jid, plat, png):
    fp = scan_file(jobs, jid, plat)
    with open(fp + ".tmp", "wb") as f:
        f.write(png)
    os.replace(fp + ".tmp", fp)


def remove_scan(jobs, jid, plat):
    try:
        os.remove(scan_file(jobs, jid, plat))
    except OSError:
        pass


def scan_png(jobs, jid, plat):
    """The code a job's platform waits on now: (png, when it was sent), or (None, None) once it is over."""
    st = read_json(os.path.join(jobs, jid, "status.json")) or {}
    entry = st.get("platforms", {}).get(plat) or {}
    if entry.get("state") != "running" or not entry.get("scan"):
        return None, None
    try:
        with open(scan_file(jobs, jid, plat), "rb") as f:
            return f.read(), entry["scan"]
    except OSError:
        return None, None


def small_jpeg(data):
    if not data.startswith(b"\xff\xd8") or not data.endswith(b"\xff\xd9"):
        return False
    pos = 2
    while pos + 8 < len(data) and data[pos] == 255:
        marker = data[pos + 1]
        size = int.from_bytes(data[pos + 2:pos + 4], "big")
        if size < 2 or pos + 2 + size > len(data):
            break
        if marker in (0xc0, 0xc1, 0xc2):
            return size >= 8 and all(0 < int.from_bytes(data[i:i+2], "big") <= 256 for i in (pos + 5, pos + 7))
        pos += 2 + size
    return False


def mac_kind():
    """What this Mac is, for the phones' device icon (macmini, macbook, imac; mac otherwise)."""
    try:
        model = subprocess.run(["/usr/sbin/sysctl", "-n", "hw.model"], capture_output=True, text=True, timeout=5).stdout
    except (OSError, subprocess.SubprocessError):
        return "mac"
    for prefix, kind in (("Macmini", "macmini"), ("MacBook", "macbook"), ("iMac", "imac")):
        if model.startswith(prefix):
            return kind
    return "mac"


ACCOUNT_ID = re.compile(r"(?:default|a_[0-9a-f]{8})")


def valid_account(value):
    return isinstance(value, str) and ACCOUNT_ID.fullmatch(value) is not None


def clean_account(a, photo_limit):
    if not isinstance(a, dict) or a.get("state") not in ("in", "out", "unknown"):
        return None
    checked = a.get("checked")
    if type(checked) not in (int, float) or not 0 < checked < 1e16:
        return None
    row = {"state": a["state"], "checked": checked}
    if row["state"] == "unknown":
        row["why"] = label(a.get("why"), "页面上没找到账号信息")
    if row["state"] == "in":
        row["name"] = label(a.get("name"), "已登录（没读到昵称）", 80)
        number = label(a.get("number"), limit=100)
        if number:
            row["number"] = number
        if small_jpeg(decode_image(a.get("photo"), photo_limit)):
            row["photo"] = a["photo"]
        saved = clean_saved(a.get("saved"))
        if saved:
            row["saved"] = saved
    return row


def clean_saved(raw):
    if not isinstance(raw, list):
        return []
    out = []
    for entry in raw[:20]:
        name = label(entry.get("name"), limit=80) if isinstance(entry, dict) else ""
        if not name or any(x["name"] == name for x in out):
            continue
        row = {"name": name}
        number = label(entry.get("number"), limit=100)
        if number:
            row["number"] = number
        out.append(row)
    return out


SWITCH_STATES = ("running", "done", "failed")
SWITCH_TTL = float(os.environ.get("PUBFLOW_SWITCH_TTL_S", "600"))


def clean_switch(raw):
    """A device 发布机's last 切换, as its heartbeat says it (`switching`)."""
    if not isinstance(raw, dict) or not ID_RE.match(str(raw.get("id", ""))) or raw.get("state") not in SWITCH_STATES:
        return None
    if raw.get("platform") not in DEVICE_PLATFORMS:
        return None
    row = {"id": raw["id"], "platform": raw["platform"], "name": label(raw.get("name"), limit=80), "state": raw["state"],
           "message": label(raw.get("message"), limit=200)}
    if type(raw.get("updated")) in (int, float) and 0 < raw["updated"] < 1e16:
        row["updated"] = raw["updated"]
    return row


def clean_accounts(raw):
    if not isinstance(raw, dict):
        return {}
    return {p: row for p in MAC_PLATFORMS + ("mo",)
            if (row := clean_account(raw.get(p), 65536))}


def clean_platform_accounts(raw, defaults):
    result = {}
    for p in MAC_PLATFORMS:
        rows = {}
        if p in defaults:
            rows["default"] = clean_account(defaults[p], 32768)
        entries = raw.get(p)
        if isinstance(entries, list):
            for entry in entries:
                aid = entry.get("id") if isinstance(entry, dict) else None
                if not valid_account(aid) or aid in rows or len(rows) >= 20:
                    continue
                row = clean_account(entry, 32768)
                if row:
                    rows[aid] = row
        result[p] = [dict(row, id=aid) for aid, row in rows.items()]
    return result


def account_snapshot(root, worker):
    revision = worker.get("accountsRevision")
    if revision:
        snapshot = read_json(os.path.join(root, "accounts.json"), {})
        if snapshot.get("revision") == revision:
            return snapshot
    return {}


def account_rows(root, worker, snapshot=None):
    if snapshot is None:
        snapshot = account_snapshot(root, worker)
    if "accounts" in snapshot:
        return snapshot["accounts"]
    # Old workers report booleans only. Preserve the old result and its available timestamp.
    return {p: dict(state="in", name="已登录（没读到昵称）", checked=worker.get("loginsChecked") or worker["seen"])
            if logged else dict(state="out", checked=worker.get("loginsChecked") or worker["seen"])
            for p, logged in worker.get("logins", {}).items() if p in MAC_PLATFORMS}


def lookup_account(root, worker, platform, account):
    snapshot = account_snapshot(root, worker)
    if account == "default":
        return account_rows(root, worker, snapshot).get(platform, {})
    if "account" in worker.get("capabilities", []):
        for row in snapshot.get("platformAccounts", {}).get(platform, []):
            if row["id"] == account:
                return row
    return {}


def login_sessions(pub):
    sessions = LOGIN_SESSIONS.setdefault(pub, {})
    t = time.time()
    for sid, s in list(sessions.items()):
        if s["state"] in ACTIVE_LOGIN and (t >= s["deadline"] or t - s["contact"] > (15 if s["state"] == "qr" else 90)):
            set_login_state(s, "expired", "登录已过期，请重新点去登录")
        if s["state"] not in ACTIVE_LOGIN and t - s["updated"] > 600:
            del sessions[sid]
    return sessions


def set_login_state(s, state, message, image=None):
    if (state, message, image) != (s["state"], s["message"], s.get("image")):
        s.update(state=state, message=message, image=image, updated=time.time())


class Registry:
    """Access under LOCK. Use a single transaction for each credential transition."""
    def __init__(self, pin=None):
        self.pin = pin
        dbpath = os.path.join(DATA, "registry.sqlite3")
        fd = os.open(dbpath, os.O_CREAT | os.O_RDWR, 0o600)
        os.fchmod(fd, 0o600)
        os.close(fd)
        self.db = sqlite3.connect(dbpath, check_same_thread=False)
        self.db.row_factory = sqlite3.Row
        self.db.executescript("""
            CREATE TABLE IF NOT EXISTS publishers(id TEXT PRIMARY KEY, name TEXT NOT NULL,
                worker_hash TEXT UNIQUE, created REAL NOT NULL);
            CREATE TABLE IF NOT EXISTS devices(id TEXT PRIMARY KEY, publisher TEXT NOT NULL,
                token_hash TEXT NOT NULL UNIQUE, name TEXT, model TEXT, kind TEXT NOT NULL,
                created REAL NOT NULL, last_used REAL, revoked INTEGER NOT NULL DEFAULT 0);
            CREATE TABLE IF NOT EXISTS pairings(id TEXT PRIMARY KEY, publisher TEXT NOT NULL,
                code_hash TEXT NOT NULL, created REAL NOT NULL, expires REAL NOT NULL, state TEXT NOT NULL,
                check_code TEXT, poll_hash TEXT, phone_name TEXT, phone_model TEXT, device TEXT);
            CREATE UNIQUE INDEX IF NOT EXISTS issued_code ON pairings(code_hash);
            CREATE INDEX IF NOT EXISTS pairing_expiry ON pairings(state,expires);
            CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value TEXT);
        """)
        # Only this connection can see the plaintext waiting for delivery. TEMP stays
        # in RAM and participates in the same transaction as the durable state change.
        self.db.execute("PRAGMA temp_store=MEMORY")
        self.db.execute("CREATE TEMP TABLE delivery(id TEXT PRIMARY KEY, token TEXT NOT NULL)")
        self.windows = {"claim": {}, "result": {}, "signin": {}}
        self.misses = {}
        self.claims_per_minute = CLAIMS_PER_MINUTE
        with self.db:
            row = self.one("SELECT value FROM meta WHERE key='owner'")
            if row:
                self.owner = row["value"]
            else:
                name = label(read_json(os.path.join(DATA, "worker.json"), {}).get("name"), "发布机")
                self.owner = self.publisher_new(name, None)["id"]
                self.db.execute("INSERT INTO meta VALUES ('owner',?)", (self.owner,))
            self.expire_pairings(restart=True)

    def one(self, sql, *args):
        return self.db.execute(sql, args).fetchone()

    def root(self, pub):
        return DATA if pub == self.owner else os.path.join(DATA, "pubs", pub)

    def publisher_new(self, name, worker_hash):
        pub = new_id("p_")
        self.db.execute("INSERT INTO publishers VALUES (?,?,?,?)", (pub, name, worker_hash, time.time()))
        return {"id": pub, "name": name}

    def publisher(self, pub):
        return dict(self.one("SELECT id,name FROM publishers WHERE id=?", pub))

    def device_new(self, pub, kind, name, model):
        token = "pfd_" + secrets.token_urlsafe(32)
        did = new_id("d_")
        self.db.execute("""INSERT INTO devices(id,publisher,token_hash,name,model,kind,created)
            VALUES (?,?,?,?,?,?,?)""", (did, pub, digest(token), name, model, kind, time.time()))
        return {"token": token, "device": {"id": did, "name": name}}

    def legacy(self):
        row = self.one("SELECT value FROM meta WHERE key='legacy_used'")
        return {"id": "legacy", "name": "旧手机令牌", "kind": "legacy", "model": "",
                "created": None, "lastUsed": float(row[0]) if row else None}

    def identity(self, header):
        if not header.startswith("Bearer "):
            return None
        hashed = digest(header[7:].strip())
        for role in ("worker", "device"):
            if hmac.compare_digest(hashed, HASHES.get(role, "")):
                if role == "worker":
                    return role, self.owner, None
                last = self.legacy()["lastUsed"]
                if last is None or time.time() - last >= 300:
                    self.db.execute("INSERT OR REPLACE INTO meta VALUES ('legacy_used',?)", (time.time(),))
                return role, self.owner, "legacy"
        pub = self.one("SELECT id FROM publishers WHERE worker_hash=?", hashed)
        if pub:
            return "worker", pub["id"], None
        d = self.one("SELECT * FROM devices WHERE token_hash=?", hashed)
        if d:
            t = time.time()
            if not d["revoked"] and d["last_used"] is None and d["kind"] == "phone" and t - d["created"] >= 86400:
                self.db.execute("UPDATE devices SET revoked=1 WHERE id=?", (d["id"],))
                return "revoked", None, None
            if d["revoked"]:
                return "revoked", None, None
            if d["last_used"] is None or t - d["last_used"] >= 300:
                self.db.execute("UPDATE devices SET last_used=? WHERE id=?", (t, d["id"]))
            return "device", d["publisher"], d["id"]
        return None

    def expire_pairings(self, restart=False):
        t = time.time()
        rows = self.db.execute("SELECT id,device FROM pairings WHERE state='approved' AND (expires<=? OR ?)",
                               (t, restart)).fetchall()
        for row in rows:
            self.db.execute("DELETE FROM delivery WHERE id=?", (row["id"],))
            self.db.execute("UPDATE devices SET revoked=1 WHERE id=?", (row["device"],))
            self.db.execute("UPDATE pairings SET state='expired' WHERE id=?", (row["id"],))
        self.db.execute("UPDATE pairings SET state='expired' WHERE state IN ('waiting','pending') AND expires<=?", (t,))

    def issue(self, pub):
        self.db.execute("""UPDATE pairings SET state='expired' WHERE publisher=?
                           AND state IN ('waiting','pending')""", (pub,))
        pid = new_id("pr_")
        t = time.time()
        while True:
            if self.pin:
                # 4 random letters (923,521 codes: guessing stays bounded by the claim limits) and their commitment.
                head = "".join(secrets.choice(CODE_ALPHABET) for _ in range(4))
                code = head + code_commitment(head, self.pin)
            else:
                code = "".join(secrets.choice(CODE_ALPHABET) for _ in range(8))
            hashed = digest(code)
            if not self.one("SELECT id FROM pairings WHERE code_hash=?", hashed):
                break
        self.db.execute("""INSERT INTO pairings(id,publisher,code_hash,created,expires,state)
                           VALUES (?,?,?,?,?,'waiting')""", (pid, pub, hashed, t, t + 600))
        return {"id": pid, "code": code, "expires": t + 600}

    def limited(self, action, ip, limit):
        window = self.windows[action].setdefault(ip, deque())
        t = time.monotonic()
        while window and t - window[0] >= 60:
            window.popleft()
        if len(window) >= limit:
            return True
        window.append(t)
        return False

    def missed_too_often(self, source):
        """30 wrong codes (pairing or invitation) from this source in the last 10 minutes."""
        misses = self.misses.get(source)
        t = time.monotonic()
        while misses and t - misses[0] >= 600:
            misses.popleft()
        if misses is not None and not misses:
            del self.misses[source]
        return bool(misses) and len(misses) >= 30

    def missed(self, source):
        self.misses.setdefault(source, deque(maxlen=30)).append(time.monotonic())

    def claim(self, b, source):
        if self.missed_too_often(source):
            return 429, {"error": "rate limited"}
        code = b.get("code")
        key = code.replace("-", "").replace(" ", "").upper() if isinstance(code, str) else ""
        r = self.one("SELECT * FROM pairings WHERE code_hash=? AND state='waiting'", digest(key))
        if not r:
            self.missed(source)
            return 404, {"error": "bad code"}
        name, model = phone_label(b)
        check = pairing_check(key, self.pin)
        poll = secrets.token_urlsafe(32)
        self.db.execute("""UPDATE pairings SET state='pending',phone_name=?,phone_model=?,
            check_code=?,poll_hash=? WHERE id=?""", (name, model, check, digest(poll), r["id"]))
        return 200, {"id": r["id"], "check": check, "poll": poll, "expires": r["expires"],
                     "publisher": {"name": self.publisher(r["publisher"])["name"]}}

    def result(self, pid, poll):
        r = self.one("SELECT * FROM pairings WHERE id=?", pid)
        if not r or not isinstance(poll, str) or not hmac.compare_digest(digest(poll), r["poll_hash"] or ""):
            return 404, {"error": "not found"}
        result = {"state": r["state"]}
        if r["state"] == "approved":
            result.update(token=self.one("SELECT token FROM delivery WHERE id=?", pid)[0], publisher=self.publisher(r["publisher"]),
                          device={"id": r["device"], "name": r["phone_name"]})
            self.db.execute("DELETE FROM delivery WHERE id=?", (pid,))
            self.db.execute("UPDATE pairings SET state='done' WHERE id=?", (pid,))
        return 200, result

    def pairing(self, pub, pid, action):
        r = self.one("SELECT * FROM pairings WHERE id=? AND publisher=?", pid, pub)
        if not r:
            return 404, {"error": "not found"}
        if not action:
            phone = {"name": r["phone_name"], "model": r["phone_model"]} if r["poll_hash"] else None
            return 200, {"state": r["state"], "expires": r["expires"], "phone": phone, "check": r["check_code"]}
        if r["state"] != "pending":
            return 409, {"error": "not pending"}
        if action == "deny":
            self.db.execute("UPDATE pairings SET state='denied' WHERE id=?", (pid,))
            return 200, {"ok": True}
        d = self.device_new(pub, "phone", r["phone_name"], r["phone_model"])
        self.db.execute("UPDATE pairings SET state='approved',device=?,expires=? WHERE id=?",
                        (d["device"]["id"], time.time() + 600, pid))
        self.db.execute("INSERT INTO delivery VALUES (?,?)", (pid, d["token"]))
        return 200, {"ok": True, "device": d["device"]}

    def expire_unused_devices(self):
        self.db.execute("""UPDATE devices SET revoked=1 WHERE kind='phone' AND revoked=0
                           AND last_used IS NULL AND created<=?""", (time.time() - 86400,))

    def cleanup(self):
        self.expire_pairings()
        self.expire_unused_devices()
        for windows in self.windows.values():
            for ip in [ip for ip, q in windows.items() if time.monotonic() - q[-1] >= 60]:
                del windows[ip]
        for ip in [ip for ip, q in self.misses.items() if not q or time.monotonic() - q[-1] >= 600]:
            del self.misses[ip]


def phone_label(b):
    phone = b.get("phone")
    if not isinstance(phone, dict):
        phone = {}
    return label(phone.get("name"), "iPhone"), label(phone.get("model"))


def job_statuses(root):
    for entry in os.scandir(os.path.join(root, "jobs")):
        yield os.path.join(entry.path, "status.json")


def valid_upload_file(name):
    return bool(name in (VIDEO, COVER, MUSIC) or FILE_RE.fullmatch(name) or LIVE_RE.fullmatch(name))


def parts_dir(job, name=VIDEO):
    return os.path.join(job, "parts" if name == VIDEO else f"parts-{name}")


def clear_parts(job, name=None):
    if name is not None:
        try:
            shutil.rmtree(parts_dir(job, name))
        except FileNotFoundError:
            pass
        return
    try:
        entries = list(os.scandir(job))
    except FileNotFoundError:
        return
    for e in entries:
        if e.is_dir() and (e.name == "parts" or e.name.startswith("parts-")):
            shutil.rmtree(e.path, ignore_errors=True)


def part_sizes(job, name=VIDEO):
    try:
        with os.scandir(parts_dir(job, name)) as entries:
            return {int(e.name): e.stat().st_size for e in entries}
    except FileNotFoundError:
        return {}


def file_parts_route(parts, action, length=5):
    if (len(parts) == length and parts[0] == "jobs" and ID_RE.fullmatch(parts[1])
            and parts[2] == "files" and valid_upload_file(parts[3]) and parts[4] == action):
        return parts[3]
    return None


def cancel_job(fp, st):
    untouched = st["state"] == "claimed" and all(v.get("state") == "queued" for v in st["platforms"].values())
    if st.get("verifySubmission") or (st["state"] not in ("uploading", "queued", "scheduled") and not untouched):
        return False
    st["state"] = "cancelled"
    st["finished"] = now()
    for k in st["platforms"]:
        st["platforms"][k].update(state="failed", message="已撤回")
    clear_parts(os.path.dirname(fp))
    write_json(fp, st)
    return True


def request_cancel(fp, st, can):
    """A job the Mac is already filling in: asked to stop. True when asked; False when
    every platform that is left has already pressed 发布 (sent, or being checked), where nothing can be taken back. The Mac stops
    the one it is filling and gives back the ones it has not begun; a platform already sent keeps its result."""
    if not can or st.get("state") != "claimed" or st.get("verifySubmission"):
        return False
    open_ = [v for v in st["platforms"].values()
             if v.get("state") == "queued" or (v.get("state") == "running" and not v.get("phase"))]
    if not open_:
        return False
    st.setdefault("cancelRequested", now())
    write_json(fp, st)
    return True


def count_of(spec, n):
    """How many of the job's n images a platform posts: its "count" (at least 1), or all. None when unusable."""
    c = spec.get("count")
    if c is None:
        return n
    if isinstance(c, bool) or not isinstance(c, int) or c < 1:
        return None
    return min(c, n)


def clean_article(raw, images):
    """The article a 文章 job carries (title, summary, cover and blocks of heading/text/photo), or None when unusable.
    Photos name the job's NN.jpg files."""
    if not isinstance(raw, dict):
        return None
    blocks = raw.get("blocks")
    if not isinstance(blocks, list) or not 0 < len(blocks) <= MAX_ARTICLE_BLOCKS:
        return None
    out, total = [], 0
    for b in blocks:
        if not isinstance(b, dict) or b.get("kind") not in ("heading", "text", "photo"):
            return None
        text = str(b.get("text") or "")[:20000]
        total += len(text)
        item = {"kind": b["kind"], "text": text}
        if b["kind"] == "photo":
            if b.get("photo") not in images:
                return None
            item["photo"] = b["photo"]
        out.append(item)
    cover = raw.get("cover")
    if cover is not None and cover not in images:
        return None
    title = str(raw.get("title") or "")[:100]
    if total > MAX_ARTICLE_TEXT or not (title or total or images):
        return None
    return {"title": title, "summary": str(raw.get("summary") or "")[:240], "cover": cover, "blocks": out}


def parse_time(s):
    try:
        return datetime.fromisoformat(s.replace("Z", "+00:00")).timestamp()
    except (AttributeError, ValueError):
        return None


# A job the Mac claimed but never started (it crashed, or its disk was full) and a platform that started
# but never reported back both end as failed, so the phone stops showing 发布中 and 发布 works again.
CLAIM_GRACE = 10 * 60
RUN_LIMIT = 25 * 60   # the Mac gives one platform at most 15 minutes; the Live path through Mika reports
                      # progress at least every minute, so this only fires when the Mac goes quiet
CAPTION_LIMIT = 6 * 60


def settle(st):
    """Sets the job state from its platforms once none is still pending."""
    states = [v.get("state") for v in st.get("platforms", {}).values()]
    if states and all(s in ("done", "failed", "needs_user") for s in states):
        st["state"] = "done" if all(s == "done" for s in states) else "failed"
        st["finished"] = now()


def end_cancelled(fp, st):
    """settle(), and a job asked to stop whose every platform ended as 已撤回 ends as cancelled, as a taken-back one does."""
    settle(st)
    if st.get("cancelRequested") and st.get("state") == "failed" and st["platforms"] and all(
            v.get("state") == "failed" and str(v.get("message")).startswith("已撤回") for v in st["platforms"].values()):
        st["state"] = "cancelled"
        clear_parts(os.path.dirname(fp))


def expire(st, seen):
    """Apply the offline and claimed-job deadlines. seen belongs to this job's publisher; hold LOCK."""
    if not st or st.get("state") not in ("claimed", "scheduled", "queued"):
        return False
    plats = st.get("platforms", {})
    t = time.time()
    claimed = parse_time(st.get("claimed")) or t
    last = parse_time(st.get("progressed")) or claimed
    running = any(v.get("state") == "running" for v in plats.values())
    if st["state"] != "claimed":
        due = parse_time(st.get("schedule") or st.get("submitted"))
        if due is None or t - seen <= 180 or t - max(due, seen) <= 1800:
            return False
        msg = "发布机连不上，等了 30 分钟没发出去，可以重发"
    elif running:
        if t - last <= RUN_LIMIT:
            return False
        msg = "Mac 发到一半没了回音，先去平台上看看发出去没有，再决定要不要重发"
        started = st.setdefault("started", [])
        started += [k for k, v in plats.items() if v.get("state") == "running" and k not in started]
    elif t - last > CLAIM_GRACE:
        # Claimed and not going on: nothing started (it crashed, its disk was full), or it stopped between platforms (its
        # token stopped working, the relay did not confirm a start): the platforms not started are given back as not sent.
        part = any(v.get("state") in ("done", "failed", "needs_user") for v in plats.values())
        msg = "Mac 发完一部分就停了，这个平台没发出去，可以重发" if part else "Mac 领了任务却没开始，这条没发出去，可以重发"
    else:
        return False
    for k, v in plats.items():
        if v.get("state") not in ("done", "failed", "needs_user"):
            if st.get("verifySubmission"):
                v.update(state="needs_user", message="平台定时到点后没核实到，请到作品后台确认")
            else:
                v.update(state="failed", message=msg)
    settle(st)
    return True


def expire_caption(c):
    """Fails a caption request the Mac never answered. Returns True when it changed."""
    if not c or c.get("state") not in ("queued", "running"):
        return False
    age = time.time() - (c.get("created") or time.time())
    if c["state"] == "running" and age > CAPTION_LIMIT:
        c["error"] = "Mac 没写完就没了回音，再试一次"
    elif c["state"] == "queued" and age > 2 * CAPTION_LIMIT:
        c["error"] = "Mac 不在线，没写出来"
    else:
        return False
    c["state"] = "failed"
    return True


class Handler(BaseHTTPRequestHandler):
    server_version = "pubflow-relay"
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        # one short line per request, never headers or bodies
        print("%s %s" % (self.command, self.path.split("?")[0]), flush=True)

    def setup(self):
        super().setup()
        self.rfile, self.wfile = Counted(self.rfile), Counted(self.wfile)

    def handle_one_request(self):
        # Whose request this is (`account`) is known once it is authenticated; what it moved is theirs.
        self.account = None
        self.body_from = None
        before = self.rfile.n + self.wfile.n
        try:
            super().handle_one_request()
            self.drain()
        finally:
            if ACCOUNT_MONTH and self.account:
                USAGE.add(self.account, self.rfile.n + self.wfile.n - before)

    def drain(self):
        """A route that answered without reading its body left it on the connection, where it would be read as the next
        request (a 501 behind Caddy and the Cloudflare tunnel, which keep connections open): a small one is read off,
        a big one closes the connection."""
        if self.body_from is None or self.close_connection:
            return
        n = self.headers.get("Content-Length") or "0"
        left = int(n) - (self.rfile.n - self.body_from) if n.isdigit() else SMALL_BODY + 1
        if left > SMALL_BODY:
            self.close_connection = True
        elif left > 0:
            self.rfile.read(left)

    def over(self, way):
        """Refuse a request that moves files ("up" or "down") past the month, in words the App shows; True when
        refused. Status, progress and other small requests are never refused."""
        if not ACCOUNT_MONTH and not TRAFFIC_FILE:
            return False
        t = datetime.now(timezone.utc)
        back = f"{t.month % 12 + 1} 月 1 日"
        error = None
        if way == "up" and TRAFFIC_FILE:
            m = read_json(TRAFFIC_FILE, {}) or {}
            if m.get("month") == this_month(t) and m.get("allowance") and m.get("used", 0) >= MACHINE_UPLOADS * m["allowance"]:
                error, code = f"官方服务器这个月的流量快用完了，暂停收新的稿和跨设备传图，{back}恢复；已经交出去的稿照常发。", "machine_quota_exceeded"
        if not error and ACCOUNT_MONTH and self.account:
            if USAGE.of(self.account) >= ACCOUNT_MONTH * (1 if way == "up" else DOWNLOAD_GRACE):
                gb = f"{ACCOUNT_MONTH / 1e9:g} GB"
                error = (f"这个月经官方服务器传的文件已满 {gb}，新的稿和跨设备传图要等到 {back}；已经交出去的稿照常发。"
                         if way == "up" else f"这个月经官方服务器传的文件已超过 {gb}，取文件暂停，{back}恢复。")
                code = "quota_exceeded"
        if not error:
            return False
        self.close_connection = True
        reset = datetime(t.year + t.month // 12, t.month % 12 + 1, 1, tzinfo=timezone.utc).timestamp()
        self.reply(429, {"error": error, "code": code, "resetAt": int(reset)})
        return True

    def big_body(self):
        n = self.headers.get("Content-Length") or "0"
        return not n.isdigit() or int(n) > SMALL_BODY

    def parse_request(self):
        if not super().parse_request():
            return False
        self.body_from = self.rfile.n
        lan = isinstance(self, LanHandler)
        if self.path.startswith("/api/model/") or (lan and self.path.startswith("/model/")):
            # Some local publishers embed only relay.py. Their ordinary routes still work.
            try:
                import model_proxy
            except ModuleNotFoundError as exc:
                if exc.name != "model_proxy":
                    raise
                self.close_connection = True
                self.path = "/api/model/*"  # The generic access log also gets a redacted path.
                self.reply(404 if lan else 503, {"error": "not found" if lan else "model route off"},
                           cache_control="no-store, no-transform")
            else:
                model_proxy.handle(self, DATA, lan=lan)
            return False
        return True

    # ---- helpers ----
    def reply(self, code, body=None, ctype="application/json", *, cache_control="no-store"):
        data = b""
        if body is not None:
            data = body if isinstance(body, bytes) else json.dumps(body, ensure_ascii=False).encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", cache_control)
        self.end_headers()
        if data:
            self.wfile.write(data)

    def body(self, limit):
        try:
            n = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            n = -1
        if n <= 0 or n > limit:
            self.close_connection = n != 0
            return None
        return self.rfile.read(n)

    def json_body(self, limit=MAX_JSON):
        raw = self.body(limit)
        if raw is None:
            return None
        try:
            v = json.loads(raw)
            json.dumps(v, ensure_ascii=False).encode()  # reject unpaired surrogate escapes
            return v if isinstance(v, dict) else None
        except (ValueError, RecursionError):
            return None

    def route(self):
        # One handler serves every request on a kept-alive connection: who asked is set by auth() for this one only.
        self.pub = self.device = None
        path = self.path.split("?")[0].rstrip("/")
        if not path.startswith("/api/"):
            return None, []
        return path[5:], path[5:].split("/")

    def identity(self):
        with LOCK, registry.db:
            return registry.identity(self.headers.get("Authorization", ""))

    def auth(self, *roles, reply_on_failure=True):
        role, pub, device = self.identity() or (None, None, None)
        if role in roles or (role == "worker" and pub == registry.owner and "owner" in roles):
            self.pub, self.device = pub, device
            self.root = registry.root(pub)
            self.jobs = os.path.join(self.root, "jobs")
            self.caps = os.path.join(self.root, "captions")
            self.worker = os.path.join(self.root, "worker.json")
            if space_hub:
                with LOCK:
                    space = space_hub.space_for_publisher_locked(pub)
                    self.account, stopped = space_hub.space_state_locked(space) if space else (pub, False)
                if stopped:  # admin.py disable: every key of the space stops at once
                    if reply_on_failure:
                        self.close_connection = True
                        self.reply(403, dict(space_hub.DISABLED))
                    return None
            else:
                self.account = pub
            # A big body past the month is refused whatever the route (a 发布机's, which carries posts already handed
            # in, at the later line).
            if reply_on_failure and self.big_body() and self.over("down" if role == "worker" else "up"):
                return None
            return role
        if not reply_on_failure:
            return None
        self.close_connection = True
        if role in (None, "revoked"):
            self.reply(401, {"error": role or "unauthorized"})
        else:
            self.reply(403, {"error": "forbidden"})

    def source_ip(self):
        # The web server in front writes this header over whatever the visitor sent (a Caddy in front:
        # header_up CF-Connecting-IP {remote_host}; a Cloudflare tunnel: Cloudflare's own).
        return source_key(self.headers.get("CF-Connecting-IP") or self.client_address[0])

    def body_in(self):
        """The request's body has been read; False when its time ran out first (only the entry on the network keeps
        such a time)."""
        return True

    def management(self, role, p, parts, action=None):
        if role and not self.auth(role):
            return
        public = role is None
        if public:
            ip = self.source_ip()
            claiming = p == "pairings/claim"
            with LOCK:
                limited = registry.limited("claim" if claiming else "result", ip, registry.claims_per_minute if claiming else 120)
            if limited:
                self.close_connection = True
                return self.reply(429, {"error": "rate limited"})
        b = {}
        if self.headers.get("Content-Length", "0") != "0":
            b = self.json_body(4096 if public else MAX_JSON)
            if b is None:
                self.close_connection = True
                return self.reply(400, {"error": "bad request"})
        if not self.body_in():
            return
        with LOCK, registry.db:
            if getattr(self, "device", None) and self.device_revoked():
                code, result = 401, {"error": "revoked"}
            else:
                registry.expire_pairings()
                code, result = self.management_result(p, parts, action, b)
        self.reply(code, result)

    def management_result(self, p, parts, action, b):
        db = registry.db
        if self.command == "POST" and p == "pairings/claim":
            return registry.claim(b, self.source_ip())
        if action == "result":
            return registry.result(parts[1], b.get("poll"))
        if p == "pairings":
            return 200, registry.issue(self.pub)
        if parts[0] == "pairings":
            return registry.pairing(self.pub, parts[1], action)
        if p == "publishers":
            token = "pfw_" + secrets.token_urlsafe(32)
            pub = registry.publisher_new(label(b.get("name"), "发布机"), digest(token))
            if space_hub:
                owner_space = space_hub.space_for_publisher_locked(self.pub)
                if owner_space:
                    space_hub.register_publisher_locked(pub["id"], owner_space)
            prepare_root(registry.root(pub["id"]))
            return 200, {"publisher": pub, "token": token}
        if p == "worker/accounts/remove":
            return self.remove_account(b)
        if p == "worker/use":
            return self.use_account(b)
        if p == "worker/switch":
            w = read_json(self.worker, {})
            if w.get("kind") not in ("ipad", "iphone"):
                return 409, {"error": "这台发布机不在 App 里切换账号"}
            if not w.get("seen") or time.time() - w["seen"] > 180:
                return 409, {"error": "发布机不在线"}
            sid, name = str(b.get("id", "")), label(b.get("name"), limit=80)
            if b.get("platform") != "xhs" or not ID_RE.match(sid) or not name:
                return 400, {"error": "请求内容有误"}
            running = w.get("switching") or {}
            if running.get("state") == "running" and running.get("id") != sid and time.time() - running.get("updated", 0) < 600:
                return 409, {"error": "正在切换另一个账号"}
            ask = {"id": sid, "platform": "xhs", "name": name, "asked": time.time()}
            number = label(b.get("number"), limit=100)
            if number:
                ask["number"] = number
            w["switchAsk"] = ask
            write_json(self.worker, w)
            return 200, {"id": sid}
        if p == "worker/check-logins":
            w = read_json(self.worker, {})
            if b.get("saved") is True:
                w["requested"] = w["requestedSaved"] = time.time()
                write_json(self.worker, w)
            elif time.time() - w.get("requested", 0) >= 60:
                w["requested"] = time.time()
                write_json(self.worker, w)
            return 200, {"ok": True}
        if self.command == "POST" and p == "devices/upgrade":
            if self.device != "legacy":
                return 403, {"error": "forbidden"}
            result = registry.device_new(self.pub, "phone", *phone_label(b))
            return 200, dict(result, publisher=registry.publisher(self.pub))
        if self.command == "POST" and p == "devices/local":
            hashed = b.get("hash")
            if hashed is None:
                return 200, registry.device_new(self.pub, "local", label(b.get("name"), "本机工具"), "")
            if not isinstance(hashed, str) or not re.fullmatch(r"[0-9a-f]{64}", hashed):
                return 400, {"error": "bad hash"}
            row = db.execute("SELECT id,publisher,revoked FROM devices WHERE token_hash=?", (hashed,)).fetchone()
            if row:
                if row["publisher"] != self.pub or row["revoked"]:
                    return 409, {"error": "taken"}
                return 200, {"device": {"id": row["id"]}, "hashed": True}
            did = new_id("d_")
            db.execute("""INSERT INTO devices(id,publisher,token_hash,name,model,kind,created)
                VALUES (?,?,?,?,?,?,?)""", (did, self.pub, hashed, label(b.get("name"), "手机"), "", "lan", time.time()))
            return 200, {"device": {"id": did}, "hashed": True}
        if self.command == "DELETE":
            did = self.device if p == "me" else parts[1]
            if did == "legacy" and self.pub == registry.owner:
                return 400, {"error": "legacy"}
            removed = db.execute("UPDATE devices SET revoked=1 WHERE publisher=? AND id=? AND revoked=0",
                                 (self.pub, did)).rowcount
            if not removed:
                return 404, {"error": "not found"}
            # A Mac can revoke a new phone before it collects its credential.
            for row in db.execute("SELECT id FROM pairings WHERE device=? AND state='approved'", (did,)).fetchall():
                db.execute("DELETE FROM delivery WHERE id=?", (row["id"],))
                db.execute("UPDATE pairings SET state='expired' WHERE id=?", (row["id"],))
            count = 0
            if p != "me" and b.get("cancelJobs") is True:
                for fp in job_statuses(self.root):
                    st = read_json(fp)
                    if st and st.get("by") == did and cancel_job(fp, st):
                        count += 1
            return 200, {"ok": True} if p == "me" else {"ok": True, "cancelled": count}
        if p == "me":
            device = registry.legacy() if self.device == "legacy" else registry.one(
                "SELECT id,name,kind FROM devices WHERE id=?", self.device)
            return 200, {"publisher": registry.publisher(self.pub), "device": {k: device[k] for k in ("id", "name", "kind")}}
        registry.expire_unused_devices()
        devices = db.execute("""SELECT id,name,model,kind,created,last_used AS lastUsed FROM devices
                                WHERE publisher=? AND revoked=0 ORDER BY created""", (self.pub,))
        rows = [dict(d) for d in devices]
        if self.pub == registry.owner:
            rows.append(registry.legacy())
        return 200, rows

    def publisher_name(self):
        with LOCK:
            return registry.publisher(self.pub)["name"]

    def device_revoked(self):
        """Hold LOCK. Checked again where a phone's request writes: it may have been revoked since it was let in."""
        return self.device != "legacy" and registry.one("SELECT revoked FROM devices WHERE id=?", self.device)[0]

    def contact(self):
        """A request from this publisher's Mac: it is reachable. Posts overdue by the contact before this one are settled
        first, so a Mac coming back cannot take what the phone was already told had not gone out. Hold LOCK."""
        w = read_json(self.worker, {}) or {}
        seen = w.get("seen") or 0
        if not seen:
            return  # never reported in: its first heartbeat says who it is
        t = time.time()
        if t - seen > 180:
            expire_jobs(self.root, seen)
        w["seen"] = t
        write_json(self.worker, w)

    def login_endpoint(self, role, action, sid=None):
        if not self.auth(role):
            return
        b = {}
        if self.command == "POST" and self.headers.get("Content-Length", "0") != "0":
            b = self.json_body(192 * 1024 if action == "report" else 4096)
            if b is None:
                return self.reply(400, {"error": "请求内容有误"})
        if self.command == "POST" and not self.body_in():
            return
        with LOGIN_CHANGED:
            if role == "device" and self.device_revoked():
                response = (401, {"error": "设备已解除配对"})
            else:
                response = self.login_result(action, sid, b)
        return self.reply(*response)

    def login_result(self, action, sid, b):
        sessions = login_sessions(self.pub)
        if action == "wait":
            instance = label(b.get("instance"))
            if not instance:
                return 400, {"error": "缺少发布机信息"}
            def active():
                return next((s for s in sessions.values() if s["state"] in ACTIVE_LOGIN
                             and s["instance"] == instance and s["deadline"] > time.time()), None)
            if LOGIN_WAITS.get(self.pub, 0) >= LOGIN_WAITS_PER_PUBLISHER:
                self.close_connection = True
                return 429, {"error": "rate limited"}
            LOGIN_WAITS[self.pub] = LOGIN_WAITS.get(self.pub, 0) + 1
            try:
                s = LOGIN_CHANGED.wait_for(active, 70)
            finally:
                LOGIN_WAITS[self.pub] -= 1
                if not LOGIN_WAITS[self.pub]:
                    del LOGIN_WAITS[self.pub]
            return (200, {k: s[k] for k in ("id", "platform", "account") if k in s}) if s else (204, None)
        if action == "start":
            w = read_json(self.worker, {})
            t = time.time()
            if not w.get("seen") or t - w["seen"] > 180:
                return 409, {"error": "发布机不在线"}
            if b.get("platform") not in LOGIN_SITES:
                return 400, {"error": "这个平台还不能在手机上登录"}
            if b.get("method") != "qr":
                return 400, {"error": QR_ONLY}
            account = b.get("account", "default")
            if account != "new" and not valid_account(account):
                return 400, {"error": "账号 ID 有误"}
            if account != "default" and "account" not in w.get("capabilities", []):
                return 409, {"error": "请先更新发布机"}
            if b["platform"] == "bili" and "bili" not in w.get("platforms", ()):
                return 409, {"error": "请先更新 Mac 发布机，再登录哔哩哔哩"}
            for s in sessions.values():
                if s["state"] in ACTIVE_LOGIN:
                    if (s["platform"], s.get("account", "default")) == (b["platform"], account):
                        return 200, {"id": s["id"]}
                    set_login_state(s, "failed", "已改为登录" + LOGIN_NAMES[b["platform"]] + "，这次登录已结束")
            if not w.get("remoteLogin"):
                return 409, {"error": "请先更新发布机，再点去登录"}
            if len(sessions) >= 32:
                del sessions[next(iter(sessions))]
            sid = uuid.uuid4().hex
            sessions[sid] = dict(id=sid, instance=w["instance"], platform=b["platform"], state="starting",
                                 message="正在打开登录页", updated=t, deadline=t + LOGIN_TTL, contact=t,
                                 previous=lookup_account(self.root, w, b["platform"], account).get("checked"))
            if account != "default":
                sessions[sid]["account"] = account
            if account == "new":
                known = account_snapshot(self.root, w).get("platformAccounts", {}).get(b["platform"], [])
                sessions[sid]["previousIds"] = {row["id"] for row in known}
            LOGIN_CHANGED.notify_all()
            return 200, {"id": sid}
        s = sessions.get(sid)
        if not s:
            return 404, {"error": "这次登录已结束，请重新点去登录"}
        if action == "status":
            row = {k: s[k] for k in ("state", "message", "updated")}
            if "confirmedAccount" in s:
                row["account"] = s["confirmedAccount"]
            if s["state"] == "qr":
                row["qr"] = True
            return 200, row
        if action == "image":
            return (200, s["image"], "image/png") if s["state"] == "qr" else (404, {"error": "现在没有二维码"})
        if action == "code":
            return 400, {"error": QR_ONLY}
        if action == "cancel":
            if s["state"] in ACTIVE_LOGIN:
                set_login_state(s, "failed", "已取消登录")
            return 200, {"ok": True}
        if s["instance"] != b.get("instance") or s["state"] not in ACTIVE_LOGIN:
            return 409, {"error": "这次登录已结束"}
        s["contact"] = time.time()
        state = b.get("state")
        if state == "done":
            w = read_json(self.worker, {})
            target = s.get("account", "default")
            aid = b.get("account", "default")
            if not valid_account(aid) or (target == "new" and aid == "default") or (target != "new" and aid != target):
                return 400, {"error": "登录账号与请求不符"}
            if aid in s.get("previousIds", ()):
                return 400, {"error": "添加账号需要独立的新资料"}
            account = lookup_account(self.root, w, s["platform"], aid)
            if (not b.get("revision") or w.get("accountsRevision") != b["revision"]
                    or w.get("instance") != s["instance"] or account.get("state") != "in"
                    or account.get("checked") == s["previous"]):
                return 400, {"error": "账号还没有检查好"}
            if aid != "default":
                s["confirmedAccount"] = aid
            set_login_state(s, "done", "登录好了，账号已经检查过")
        elif state == "qr":
            img = decode_image(b["image"], 128 * 1024) if "image" in b else s.get("image")
            if not img or not img.startswith(b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR"):
                return 400, {"error": "二维码图片读不出来"}
            app = {"xhs": "小红书", "dy": "抖音", "bili": "哔哩哔哩", "sph": "微信", "wx": "微信"}.get(s["platform"])
            if not app:
                return 400, {"error": "这个平台没有登录二维码"}
            whom = {"sph": "（视频号的管理员微信）", "wx": "（公众号的管理员微信）"}.get(s["platform"], "")
            set_login_state(s, "qr", f"打开已登录的{app}{whom}扫一扫，核对账号后确认登录。可以用另一台设备显示这张码。", img)
        elif state == "device":
            set_login_state(s, "device", label(b.get("message"), "请在发布机上完成登录", 160))
        elif state in ("failed", "starting"):
            set_login_state(s, state, label(b.get("message"), "正在打开登录页" if state == "starting" else "登录失败，请再试一次"))
        elif state != "contact":
            return 400, {"error": "登录状态有误"}
        return 200, {"ok": True}

    def use_account(self, b):
        """在用: which logged-in account posts a platform's photos and videos, kept here so every phone sees the
        same. The 发布机 keeps every account logged in; a post names the one it goes out on."""
        platform, aid, kinds = b.get("platform"), b.get("account"), b.get("kinds", ["photo", "video"])
        if platform not in MAC_PLATFORMS or not valid_account(aid):
            return 400, {"error": "请选择要用的账号"}
        if not isinstance(kinds, list) or not kinds or any(k not in ("photo", "video") for k in kinds):
            return 400, {"error": "请选择图文或视频"}
        w = read_json(self.worker, {})
        if aid != "default":
            if "account" not in w.get("capabilities", []):
                return 409, {"error": "请先更新发布机"}
            if lookup_account(self.root, w, platform, aid).get("state") != "in":
                return 409, {"error": "这个账号没有登录，请先登录"}
        uses = w.get("uses") if isinstance(w.get("uses"), dict) else {}
        for k in kinds:
            if aid == "default":
                uses.pop(f"{platform}.{k}", None)
            else:
                uses[f"{platform}.{k}"] = aid
        w["uses"] = uses
        write_json(self.worker, w)
        return 200, {"uses": uses}

    def remove_account(self, b):
        platform, aid = b.get("platform"), b.get("account")
        if platform not in MAC_PLATFORMS or not valid_account(aid) or aid == "default":
            return 400, {"error": "请选择可移除的账号，默认账号不能移除"}
        w = read_json(self.worker, {})
        if "account" not in w.get("capabilities", []):
            return 409, {"error": "请先更新发布机"}
        affected = []
        for fp in job_statuses(self.root):
            st = read_json(fp, {})
            row = st.get("platforms", {}).get(platform, {})
            if st.get("state") not in ("queued", "scheduled") or row.get("state") not in ("queued", "scheduled"):
                continue
            manifest = read_json(os.path.join(os.path.dirname(fp), "manifest.json"), {})
            if (manifest.get("platforms", {}).get(platform) or {}).get("account") == aid:
                affected.append((fp, st, {"id": st["id"], "title": manifest.get("title", ""), "schedule": st.get("schedule")}))
        if affected and b.get("force") is not True:
            return 409, {"error": "还有稿子要用这个账号", "jobs": [info for _, _, info in affected]}
        for fp, st, _ in affected:
            if st.get("verifySubmission"):
                st["platforms"][platform].update(state="needs_user", message="所选账号已移除，定时作品没核实到")
            else:
                st["platforms"][platform].update(state="failed", message="所选账号已移除")
            settle(st)
            write_json(fp, st)
        t = time.time()
        pending = [item for item in w.get("removals", []) if item["expires"] > t]
        if not any(item["platform"] == platform and item["account"] == aid for item in pending):
            pending.append(dict(platform=platform, account=aid, expires=t + 600))
        w["removals"] = pending
        write_json(self.worker, w)
        return 200, {"ok": True}

    def heartbeat(self, b):
        with LOCK, registry.db:
            w = read_json(self.worker, {})
            t = time.time()
            seen = w.get("seen") or 0
            if t - seen > 180:
                expire_jobs(self.root, seen)
            instance = label(b.get("instance"))
            instances = recent_instances(w, t)
            if instance:
                instances[instance] = t
            checked = b.get("loginsChecked")
            if type(checked) not in (float, int) or not 0 <= checked < 1e16:
                checked = None
            # When a new check result reached the relay, by the relay's own clock: the Mac's clock may be off, and a
            # request is compared with this, not with the time the Mac says it checked.
            answered = w.get("checkedAt", 0)
            if "completedSweep" in b:
                sweep = label(b.get("completedSweep"))
                if sweep and sweep != w.get("completedSweep"):
                    answered = t
                w["completedSweep"] = sweep
            elif checked is not None and checked != w.get("loginsChecked"):
                answered = t
            name = label(b.get("name"), registry.publisher(self.pub)["name"])
            requested = w.get("requested", 0)
            logins = b.get("logins")
            w.update(seen=t, name=name, instances=instances, instance=instance, version=label(b.get("version")),
                     busy=b.get("busy") is True, doing=clean_doing(b.get("doing")), loginsChecked=checked, checkedAt=answered,
                     attention=browser_attention(b.get("attention")),
                     logins={k: v for k, v in logins.items() if k in PLATFORMS and type(v) is bool}
                            if isinstance(logins, dict) else {})
            capabilities = b.get("capabilities")
            w["capabilities"] = [k for k in ("account", "nativeSchedule", "wxNativeSchedule", "cancel") if isinstance(capabilities, list) and k in capabilities]
            multi = "account" in w["capabilities"]
            full = b.get("platformAccounts") if multi else None
            revision = label(b.get("accountsRevision"))
            if revision and (isinstance(b.get("accounts"), dict) or isinstance(full, dict)):
                snapshot = {"revision": revision, "accounts": clean_accounts(b.get("accounts"))}
                if isinstance(full, dict):
                    snapshot["platformAccounts"] = clean_platform_accounts(full, snapshot["accounts"])
                    # Accept a defaults-only or roster-only client, with the same default portrait at both URLs.
                    for p, rows in snapshot["platformAccounts"].items():
                        default = next((r for r in rows if r["id"] == "default"), None)
                        if default and (p in snapshot["accounts"] or "accounts" not in b):
                            snapshot["accounts"][p] = {k: v for k, v in default.items() if k != "id"}
                write_json(os.path.join(self.root, "accounts.json"), snapshot, private=True)
                w["accountsRevision"] = revision
            elif revision != w.get("accountsRevision"):
                w.pop("accountsRevision", None)
            pending = []
            for item in w.get("removals", []):
                p = item["platform"]
                if item["expires"] <= t:
                    continue
                if isinstance(full, dict) and isinstance(full.get(p), list) and not any(
                        isinstance(row, dict) and row.get("id") == item["account"] for row in full[p]):
                    continue
                pending.append(item)
            w["removals"] = pending
            w["kind"] = b.get("kind") if b.get("kind") in ("macmini", "macbook", "imac", "ipad", "iphone") else "mac"
            offered = b.get("platforms")
            if w["kind"] in ("ipad", "iphone"):
                w["platforms"] = DEVICE_PLATFORMS
                can = b.get("can")
                w["can"] = [c for c in DEVICE_CAN if isinstance(can, list) and c in can]
            else:
                w.pop("can", None)
                w["platforms"] = [p for p in MAC_PLATFORMS if p in offered] if isinstance(offered, list) else LEGACY_MAC_PLATFORMS
            w["remoteLogin"] = bool(instance) and b.get("remoteLogin") == "qr"
            switching = clean_switch(b.get("switching"))
            if switching:
                w["switching"] = switching
            ask = w.get("switchAsk")
            if ask and switching and switching["id"] == ask["id"]:
                w.pop("switchAsk", None)
            elif ask and t - ask.get("asked", 0) >= SWITCH_TTL:
                w.pop("switchAsk", None)
                w["switching"] = {"id": ask["id"], "platform": ask["platform"], "name": ask["name"], "state": "failed",
                                                                    "message": "已作废：%s内发布机没接到，没有切换" % (
                                      "%d 分钟" % (SWITCH_TTL // 60) if SWITCH_TTL >= 60 else "%d 秒" % SWITCH_TTL),
                                  "updated": t}
            write_json(self.worker, w)
            registry.db.execute("UPDATE publishers SET name=? WHERE id=? AND name<>?", (name, self.pub, name))
        # The phone's request (worker/check-logins) stands until a new result arrives after it. One nobody answers in
        # 10 minutes is dropped, so a Mac that cannot check (all three 没查到) does not try every minute for ever.
        ask = bool(requested) and requested > answered and t - requested < 600
        switch_ask = w.get("switchAsk")
        read_saved = ask and t - w.get("requestedSaved", 0) < 600 and w.get("requestedSaved", 0) > answered
        self.reply(200, {"ok": True, "checkLogins": ask, "accountsRevision": w.get("accountsRevision"), "loginWait": w["remoteLogin"],
                         **({"readSaved": True} if read_saved else {}),
                         **({"switchAccount": dict({k: v for k, v in switch_ask.items() if k != "asked"},
                                                   age=round(t - switch_ask.get("asked", t), 1))} if switch_ask else {}),
                         **({"removeAccounts": [{k: v for k, v in item.items() if k != "expires"} for item in pending]}
                            if multi else {})})

    # ---- verbs ----
    def do_HEAD(self):
        p, parts = self.route()
        if parts and parts[0] == "space" and space_hub is not None:
            return space_hub.handle(self, sys.modules[__name__])
        return self.reply(405, {"error": "method not allowed"})

    def do_GET(self):
        p, parts = self.route()
        if parts and parts[0] == "space" and space_hub is not None:
            return space_hub.handle(self, sys.modules[__name__])
        if p == "health":
            return self.reply(200, {"ok": True})
        if len(parts) in (2, 3) and parts[0] == "install" and INSTALL_RE.match(parts[1]) and not OFFICIAL:
            return self.install_get(parts[1], parts[2] if len(parts) == 3 else "")
        if p == "lan" and self.server.lan_url:
            if self.auth("worker"):
                return self.reply(200, {"url": self.server.lan_url, "pin": registry.pin,
                                        "name": self.publisher_name(), "publisher": self.pub})
            return
        if p == "me":
            return self.management("device", p, parts)
        if p == "devices" or (len(parts) == 2 and parts[0] == "pairings"):
            return self.management("worker", p, parts)
        if len(parts) in (3, 4) and parts[:2] == ["worker", "avatar"] and parts[2] in MAC_PLATFORMS + ("mo",):
            if not self.auth("device"):
                return
            with LOCK:
                row = lookup_account(self.root, read_json(self.worker, {}), parts[2], parts[3] if len(parts) == 4 else "default")
                img = decode_image(row.get("photo"), 65536)
            return self.reply(200, img, "image/jpeg") if img else self.reply(404, {"error": "没有头像"})
        if len(parts) in (3, 4) and parts[:2] == ["worker", "login"]:
            if len(parts) == 3 or parts[3] == "qr":
                return self.login_endpoint("device", "status" if len(parts) == 3 else "image", parts[2])
        if p == "worker":
            if not self.auth("device", "worker"):
                return
            with LOCK:
                w = read_json(self.worker, {}) or {}
                snapshot = account_snapshot(self.root, w)
                rows = account_rows(self.root, w, snapshot)
                multi = snapshot.get("platformAccounts", {}) if "account" in w.get("capabilities", []) else {}
                now = time.time()
                # A login in progress, from whichever phone started it: every phone shows it and can follow it.
                login = next(({"id": s["id"], "platform": s["platform"], "account": s.get("account", "default"),
                               "state": s["state"], "message": s.get("message", "")}
                              for s in login_sessions(self.pub).values()
                              if s["state"] in ACTIVE_LOGIN and s["deadline"] > now), None)
            for a in [*rows.values(), *(a for accounts in multi.values() for a in accounts)]:
                if a.pop("photo", None):
                    a["avatar"] = True
            seen = w.get("seen")
            t = time.time()
            return self.reply(200, {"online": seen is not None and t - seen <= 180,
                                    "name": w.get("name") or self.publisher_name(), "logins": w.get("logins", {}),
                                    "lastSeen": seen, "busy": w.get("busy", False),
                                    "doing": w.get("doing") if w.get("busy") else None, "attention": w.get("attention"),
                                    "instances": len(recent_instances(w, t)), "kind": w.get("kind", "mac"),
                                    "accounts": rows,
                                    "uses": w.get("uses") if isinstance(w.get("uses"), dict) else {},
                                    **({"login": login} if login else {}),
                                    **({"capabilities": w["capabilities"], "platformAccounts": multi}
                                       if w.get("capabilities") else {}),
                                    # An iPad or iPhone 发布机 posts 朋友圈 and 小红书实况 in their apps; a Mac the web platforms.
                                    # What an iPad or iPhone said it publishes (`PublisherCan`): a 音乐图集 goes only to one saying so.
                                    **({"can": w["can"]} if w.get("can") and w.get("kind") in ("ipad", "iphone") else {}),
                                    "platforms": DEVICE_PLATFORMS if w.get("kind") in ("ipad", "iphone")
                                    else [*w.get("platforms", LEGACY_MAC_PLATFORMS)] + (["mo"] if "mo" in rows else []),
                                    "loginsChecked": w.get("loginsChecked"), "lastClaim": w.get("lastClaim"),
                                    **({"switching": w["switching"]} if w.get("switching") else {}),
                                    "upload": {"partBytes": PART_BYTES, "maxPart": MAX_PART, "maxVideo": MAX_VIDEO_TOTAL, "anyFile": True}})
        if len(parts) == 2 and parts[0] == "jobs" and ID_RE.match(parts[1]):
            if not self.auth("device", "worker"):
                return
            fp = os.path.join(self.jobs, parts[1], "status.json")
            with LOCK:
                st = read_json(fp)
                w = read_json(self.worker, {}) or {}
                if expire(st, w.get("seen", 0)):
                    write_json(fp, st)
                if st:
                    st = self.with_queue(parts[1], st, w)
            return self.reply(200, st) if st else self.reply(404, {"error": "no such job"})
        if len(parts) == 4 and parts[0] == "jobs" and ID_RE.match(parts[1]) and parts[2] == "scan" and parts[3] in PLATFORMS:
            if not self.auth("device", "worker"):
                return
            with LOCK:
                png, at = scan_png(self.jobs, parts[1], parts[3])
            if not png:
                return self.reply(404, {"error": "现在没有要扫的码"})
            return self.reply(200, png, "image/png", cache_control="no-store")
        part_file = file_parts_route(parts, "parts")
        if part_file:
            if not self.auth("device"):
                return
            with LOCK:
                error = self.upload_error(parts[1])
                if not error:
                    sizes = part_sizes(os.path.join(self.jobs, parts[1]), part_file)
            if error:
                return self.reply(*error)
            return self.reply(200, {"parts": [{"n": i, "bytes": sizes[i]} for i in sorted(sizes)]})
        if len(parts) == 4 and parts[0] == "jobs" and ID_RE.match(parts[1]) and parts[2] == "files" and (FILE_RE.match(parts[3]) or parts[3] in (VIDEO, COVER, MUSIC) or LIVE_RE.match(parts[3])):
            if not self.auth("worker") or self.over("down"):
                return
            with LOCK:
                self.contact()
            fp = os.path.join(self.jobs, parts[1], "files", parts[3])
            if not os.path.isfile(fp):
                return self.reply(404, {"error": "no such file"})
            if parts[3] == VIDEO:
                return self.send_file(fp, "video/mp4")
            if LIVE_RE.match(parts[3]):
                return self.send_file(fp, "video/quicktime")
            if parts[3] == MUSIC:
                return self.send_file(fp, "audio/mp4")
            with open(fp, "rb") as f:
                return self.reply(200, f.read(), "image/jpeg")
        if len(parts) == 2 and parts[0] == "captions" and ID_RE.match(parts[1]):
            if not self.auth("device", "worker"):
                return
            fp = os.path.join(self.caps, parts[1] + ".json")
            with LOCK:
                c = read_json(fp)
                if expire_caption(c):
                    write_json(fp, c)
            if not c:
                return self.reply(404, {"error": "no such request"})
            return self.reply(200, {k: c.get(k) for k in ("state", "title", "body", "tags", "error")})
        return self.reply(404, {"error": "not found"})

    def do_PUT(self):
        p, parts = self.route()
        if parts and parts[0] == "space" and space_hub is not None:
            return space_hub.handle(self, sys.modules[__name__])
        part_file = file_parts_route(parts, "parts", 6)
        if part_file and re.fullmatch(r"[0-9]{1,4}", parts[5]):
            if self.auth("device") and not self.over("up"):
                self.upload(parts[1], part_file, part=int(parts[5]))
            return
        if len(parts) == 4 and parts[0] == "jobs" and ID_RE.fullmatch(parts[1]) and parts[2] == "files":
            name = parts[3]
            if valid_upload_file(name):
                if self.auth("device") and not self.over("up"):
                    self.upload(parts[1], name)
                return
        return self.reply(404, {"error": "not found"})

    def do_POST(self):
        p, parts = self.route()
        if parts and parts[0] == "space" and space_hub is not None:
            return space_hub.handle(self, sys.modules[__name__])
        if p == "worker/login":
            return self.login_endpoint("device", "start")
        if p == "worker/login-wait":
            return self.login_endpoint("worker", "wait")
        if len(parts) == 4 and parts[:2] == ["worker", "login"] and parts[3] in ("report", "cancel", "code"):
            return self.login_endpoint("worker" if parts[3] == "report" else "device", parts[3], parts[2])
        if p == "pairings/claim":
            return self.management(None, p, parts)
        if len(parts) == 3 and parts[0] == "pairings":
            if parts[2] == "result":
                return self.management(None, p, parts, "result")
            if parts[2] in ("approve", "deny"):
                return self.management("worker", p, parts, parts[2])
        if p in ("worker/check-logins", "worker/switch", "worker/accounts/remove", "worker/use", "devices/upgrade"):
            return self.management("device", p, parts)
        if p in ("devices/local", "pairings", "publishers"):
            return self.management("owner" if p == "publishers" else "worker", p, parts)
        complete_file = file_parts_route(parts, "complete")
        if complete_file:
            if self.auth("device"):
                self.complete_file(parts[1], complete_file)
            return
        # phone: submit a job after uploading any files it needs
        if len(parts) == 2 and parts[0] == "jobs" and ID_RE.match(parts[1]):
            if not self.auth("device"):
                return
            m = self.json_body()
            if m is None:
                return self.reply(400, {"error": "bad manifest"})
            return self.submit(parts[1], m)
        if p == "install" and not OFFICIAL:
            if not self.auth("owner"):
                return
            return self.install_put()
        if p == "captions":
            if not self.auth("device"):
                return
            req = self.json_body()
            if req is None:
                return self.reply(400, {"error": "bad request"})
            cid = uuid.uuid4().hex[:16]
            os.makedirs(self.caps, exist_ok=True)
            clean = {k: str(req.get(k, ""))[:2000] for k in ("note", "collection", "project", "date", "look", "stock", "title", "body")}
            clean["count"] = int(req.get("count") or 0)
            # Which platform the caption is for: each one gets its own length and tone.
            plat = str(req.get("platform", ""))
            clean["platform"] = plat if plat in PLATFORMS else ""
            with LOCK:
                if self.device_revoked():
                    return self.reply(401, {"error": "revoked"})
                write_json(os.path.join(self.caps, cid + ".json"), {"id": cid, "state": "queued", "created": time.time(), "request": clean})
            return self.reply(200, {"id": cid})
        # Mac: heartbeat, claim, report
        if p == "worker/heartbeat":
            if not self.auth("worker"):
                return
            body = self.json_body(600 * 1024) if self.headers.get("Content-Length", "0") != "0" else {}
            return self.heartbeat(body) if body is not None else self.reply(400, {"error": "发布机状态有误"})
        if p == "worker/claim":
            if not self.auth("worker"):
                return
            raw = self.body(MAX_JSON)
            try:
                b = json.loads(raw) if raw else {}
            except ValueError:
                return self.reply(400, {"error": "bad claim"})
            can = (b or {}).get("can", []) if isinstance(b, dict) else None
            if not isinstance(can, list) or not all(isinstance(x, str) for x in can):
                return self.reply(400, {"error": "bad claim"})
            return self.claim(set(can))
        if p == "worker/claim-caption":
            if not self.auth("worker"):
                return
            self.body(MAX_JSON)
            return self.claim_caption()
        if len(parts) == 3 and parts[0] == "jobs" and ID_RE.match(parts[1]) and parts[2] == "status":
            if not self.auth("worker"):
                return
            b = self.json_body()
            if b is None:
                return self.reply(400, {"error": "bad status"})
            return self.update(parts[1], b)
        if len(parts) == 2 and parts[0] == "captions" and ID_RE.match(parts[1]):
            if not self.auth("worker"):
                return
            b = self.json_body()
            fp = os.path.join(self.caps, parts[1] + ".json")
            with LOCK:
                self.contact()
                c = read_json(fp)
                if not c:
                    return self.reply(404, {"error": "no such request"})
                if b is None:
                    return self.reply(400, {"error": "bad caption"})
                c["state"] = "done" if b.get("state") == "done" else "failed"
                c["title"] = str(b.get("title") or "")[:60]
                c["body"] = str(b.get("body") or "")[:2000]
                c["tags"] = [str(t)[:30] for t in (b.get("tags") or [])][:8]
                c["error"] = str(b.get("error") or "")[:200] or None
                write_json(fp, c)
            return self.reply(200, {"ok": True})
        return self.reply(404, {"error": "not found"})

    def do_DELETE(self):
        p, parts = self.route()
        if parts and parts[0] == "space" and space_hub is not None:
            return space_hub.handle(self, sys.modules[__name__])
        if p == "me" or (len(parts) == 2 and parts[0] == "devices"):
            return self.management("device" if p == "me" else "worker", p, parts)
        if len(parts) == 2 and parts[0] == "jobs" and ID_RE.match(parts[1]):
            if not self.auth("device"):
                return
            fp = os.path.join(self.jobs, parts[1], "status.json")
            with LOCK:
                if self.device_revoked():
                    return self.reply(401, {"error": "revoked"})
                st = read_json(fp)
                if not st:
                    return self.reply(404, {"error": "no such job"})
                if st.get("state") == "cancelled":
                    return self.reply(200, {"ok": True})
                if st.get("state") in ("done", "failed"):
                    return self.reply(409, {"error": "finished", "state": st["state"]})
                if not cancel_job(fp, st):
                    can = "cancel" in (read_json(self.worker, {}) or {}).get("capabilities", [])
                    if request_cancel(fp, st, can):
                        return self.reply(202, {"ok": True, "cancelling": True})
                    return self.reply(409, {"error": "already started"})
            return self.reply(200, {"ok": True})
        return self.reply(404, {"error": "not found"})

    def send_file(self, fp, ctype):
        with open(fp, "rb") as f:
            size = os.fstat(f.fileno()).st_size
            start, end = 0, size - 1
            status = 200
            ranges = self.headers.get_all("Range", [])
            if len(ranges) == 1 and "," not in ranges[0]:
                unit, equals, bounds = ranges[0].strip().partition("=")
                if unit.lower() == "bytes":
                    status = 416
                    match = re.fullmatch(r"([0-9]*)-([0-9]*)", bounds)
                    if match and any(match.groups()):
                        def offset(digits):
                            # Larger values mean EOF here. Avoid parsing unbounded integers.
                            digits = digits.lstrip("0") or "0"
                            return size if len(digits) > len(str(size)) else int(digits)

                        first, last = match.groups()
                        if first:
                            start = offset(first)
                            if last:
                                end = min(end, offset(last))
                        else:
                            start = max(0, size - offset(last))
                        if start <= end:
                            status = 206
                elif not equals or not re.fullmatch(r"[!#$%&'*+.^_`|~0-9A-Za-z-]+", unit):
                    status = 416

            length = 0 if status == 416 else end - start + 1
            self.send_response(status)
            self.send_header("Accept-Ranges", "bytes")
            if status == 206:
                self.send_header("Content-Range", f"bytes {start}-{end}/{size}")
            elif status == 416:
                self.send_header("Content-Range", f"bytes */{size}")
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(length))
            self.send_header("Cache-Control", "no-store")
            try:
                self.end_headers()
                if length:
                    f.seek(start)
                while length:
                    chunk = f.read(min(length, 1024 * 1024))
                    if not chunk:
                        break
                    self.wfile.write(chunk)
                    length -= len(chunk)
                    delay_ms = int(os.environ.get("PUBFLOW_TEST_TRANSFER_DELAY_MS", "0"))
                    if delay_ms > 0 and "/space/transfers/" in self.path:
                        time.sleep(delay_ms / 1000)
            except ConnectionError:
                self.close_connection = True

    def upload_error(self, jid):
        """Caller holds LOCK. Job ids are each publisher's own: the same id under another publisher is another job, and
        nothing here says whether one exists."""
        if self.device_revoked():
            return 401, {"error": "revoked"}
        st = read_json(os.path.join(self.jobs, jid, "status.json"))
        if st and st.get("state") != "uploading":
            return 409, {"error": "job already submitted"}
        return None

    def upload(self, jid, name, part=None):
        with LOCK:
            error = self.upload_error(jid)
        if error:
            self.close_connection = True
            return self.reply(*error)
        jpeg = name == COVER or FILE_RE.fullmatch(name)
        limit = MAX_FILE if jpeg else MAX_VIDEO if name == VIDEO else MAX_LIVE
        minimum = 1 if jpeg else 13
        if part is not None:
            minimum = 1
            limit = min(MAX_PART, MAX_FILE if jpeg else MAX_VIDEO_TOTAL if name == VIDEO else MAX_LIVE)
        try:
            n = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            n = 0
        if not minimum <= n <= limit:
            self.close_connection = True
            return self.reply(400, {"error": "bad size"})
        if part is not None and shutil.disk_usage(self.root).free < n + DISK_RESERVE:
            self.close_connection = True
            return self.reply(507, {"error": "insufficient storage"})
        # Stream outside LOCK, then atomically install only if the job is still open.
        tmp = None
        try:
            fd, tmp = tempfile.mkstemp(dir=self.root, prefix=".upload-")
            left = n
            head = b""
            with os.fdopen(fd, "wb") as f:
                while left:
                    chunk = self.rfile.read(min(left, 1024 * 1024))
                    if not chunk:
                        return self.reply(400, {"error": "short upload"})
                    if len(head) < 12:
                        head += chunk[:12 - len(head)]
                    f.write(chunk)
                    left -= len(chunk)
            if part is None and jpeg and not head.startswith(b"\xff\xd8"):
                return self.reply(400, {"error": "expected a JPEG"})
            if part is None and not jpeg and head[4:8] != b"ftyp":
                return self.reply(400, {"error": "expected an MP4" if name == VIDEO else "expected a QuickTime or MP4 video"})
            job = os.path.join(self.jobs, jid)
            key = (job, name)
            with PARTS_READY:
                if part is not None:
                    PARTS_READY.wait_for(lambda: key not in ASSEMBLING)
                error = self.upload_error(jid)
                if not error:
                    files = os.path.join(job, "files") if part is None else parts_dir(job, name)
                    os.makedirs(files, exist_ok=True)
                    fp = os.path.join(job, "status.json")
                    if not os.path.exists(fp):
                        write_json(fp, {"id": jid, "state": "uploading", "created": now(),
                                        "by": self.device, "platforms": {}})
                    os.replace(tmp, os.path.join(files, name if part is None else str(part)))
                    if part is not None:
                        os.utime(job, None)  # Retain a resumed upload for 12 hours from its latest part (UPLOAD_LIMIT).
            if error:
                return self.reply(*error)
            return self.reply(200, {"ok": True, "bytes": n})
        except OSError as e:
            if part is None or e.errno not in (errno.ENOSPC, errno.EDQUOT):
                raise
            self.close_connection = True
            return self.reply(507, {"error": "insufficient storage"})
        finally:
            if tmp and os.path.exists(tmp):
                os.remove(tmp)

    def complete_file(self, jid, name=VIDEO):
        body = self.json_body() or {}
        count, total = body.get("parts"), body.get("bytes")
        jpeg = name == COVER or FILE_RE.fullmatch(name)
        max_total = MAX_FILE if jpeg else MAX_VIDEO_TOTAL if name == VIDEO else MAX_LIVE
        job = os.path.join(self.jobs, jid)
        pdir = parts_dir(job, name)
        key = (job, name)
        with PARTS_READY:
            PARTS_READY.wait_for(lambda: key not in ASSEMBLING)
            error = self.upload_error(jid)
            if error:
                return self.reply(*error)
            if type(count) is not int or not 1 <= count <= 10000 or type(total) is not int or not 1 <= total <= max_total:
                return self.reply(400, {"error": "bad size"})
            sizes = part_sizes(job, name)
            for i in range(count):
                if i not in sizes:
                    return self.reply(409, {"error": f"missing part {i}"})
            if len(sizes) != count or sum(sizes.values()) != total:
                return self.reply(400, {"error": "part total mismatch"})
            ASSEMBLING.add(key)

        tmp = None
        try:
            if shutil.disk_usage(self.root).free < total + DISK_RESERVE:
                return self.reply(507, {"error": "insufficient storage"})
            fd, tmp = tempfile.mkstemp(dir=self.root, prefix=".upload-")
            with os.fdopen(fd, "w+b") as out:
                for i in range(count):
                    try:
                        src = open(os.path.join(pdir, str(i)), "rb")
                    except FileNotFoundError:
                        # The job may have been cancelled or cleaned up while copying.
                        with LOCK:
                            error = self.upload_error(jid)
                        return self.reply(*(error or (409, {"error": f"missing part {i}"})))
                    with src:
                        shutil.copyfileobj(src, out, 1024 * 1024)
                if out.tell() != total:
                    return self.reply(400, {"error": "part total mismatch"})
                if jpeg:
                    out.seek(0)
                    if out.read(2) != b"\xff\xd8":
                        return self.reply(400, {"error": "expected a JPEG"})
                else:
                    out.seek(4)
                    if out.read(4) != b"ftyp":
                        return self.reply(400, {"error": "expected an MP4" if name == VIDEO else "expected a QuickTime or MP4 video"})

            with LOCK:
                error = self.upload_error(jid)
                if error:
                    return self.reply(*error)
                if not os.path.isdir(pdir):
                    return self.reply(409, {"error": "missing part 0"})
                files = os.path.join(job, "files")
                os.makedirs(files, exist_ok=True)
                os.replace(tmp, os.path.join(files, name))
                clear_parts(job, name)
            return self.reply(200, {"ok": True, "bytes": total})
        except OSError as e:
            if e.errno not in (errno.ENOSPC, errno.EDQUOT):
                raise
            return self.reply(507, {"error": "insufficient storage"})
        finally:
            with PARTS_READY:
                ASSEMBLING.remove(key)
                PARTS_READY.notify_all()
            if tmp and os.path.exists(tmp):
                os.remove(tmp)

    # ---- one-time installs ----
    def install_put(self):
        n = int(self.headers.get("Content-Length") or 0)
        if n <= 0 or n > MAX_IPA:
            self.close_connection = True
            return self.reply(400, {"error": "bad size"})
        iid = secrets.token_hex(16)
        d = os.path.join(INSTALL, iid)
        os.makedirs(d)
        fp = os.path.join(d, "app.ipa")
        left = n
        with open(fp + ".part", "wb") as f:
            while left > 0:
                chunk = self.rfile.read(min(left, 1024 * 1024))
                if not chunk:
                    break
                f.write(chunk)
                left -= len(chunk)
        if left:
            shutil.rmtree(d, ignore_errors=True)
            return self.reply(400, {"error": "short upload"})
        os.replace(fp + ".part", fp)
        write_json(os.path.join(d, "meta.json"), {
            "created": time.time(), "downloads": 0,
            "bundle": re.sub(r"[^A-Za-z0-9.-]", "", self.headers.get("X-Pubflow-Bundle", ""))[:100],
            "version": re.sub(r"[^0-9.]", "", self.headers.get("X-Pubflow-Version", ""))[:20] or "1.0",
            "title": re.sub(r"[^A-Za-z0-9 ._-]", "", self.headers.get("X-Pubflow-Title", ""))[:40] or "PubFlow",
        })
        return self.reply(200, {"id": iid, "page": "%s/api/install/%s" % (PUBLIC, iid), "expires_in": INSTALL_TTL})

    def install_get(self, iid, what):
        d = os.path.join(INSTALL, iid)
        mp = os.path.join(d, "meta.json")
        meta = read_json(mp)
        if not meta or time.time() - meta.get("created", 0) > INSTALL_TTL:
            return self.reply(410, "这个安装链接已经失效了".encode(), "text/plain; charset=utf-8")
        base = "%s/api/install/%s" % (PUBLIC, iid)
        if what == "":
            link = "itms-services://?action=download-manifest&url=" + urllib.parse.quote(base + "/manifest.plist", safe="")
            page = INSTALL_PAGE.replace("VERSION", htmllib.escape(meta["version"])).replace("LINK", htmllib.escape(link))
            return self.reply(200, page.encode(), "text/html; charset=utf-8")
        if what == "manifest.plist":
            xml = (INSTALL_MANIFEST.replace("IPA", htmllib.escape(base + "/app.ipa"))
                   .replace("BUNDLE", htmllib.escape(meta["bundle"])).replace("VERSION", htmllib.escape(meta["version"]))
                   .replace("TITLE", htmllib.escape(meta["title"])))
            return self.reply(200, xml.encode(), "text/xml; charset=utf-8")
        if what == "app.ipa":
            with LOCK:
                meta = read_json(mp) or meta
                meta["downloads"] = meta.get("downloads", 0) + 1
                write_json(mp, meta)
            if meta["downloads"] > INSTALL_MAX_DOWNLOADS:
                return self.reply(410, "下载次数用完了".encode(), "text/plain; charset=utf-8")
            fp = os.path.join(d, "app.ipa")
            size = os.path.getsize(fp)
            self.send_response(200)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Content-Length", str(size))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            with open(fp, "rb") as f:
                shutil.copyfileobj(f, self.wfile, 1024 * 1024)
            return None
        return self.reply(404, {"error": "not found"})

    # ---- job logic ----
    def submit(self, jid, m):
        job = os.path.join(self.jobs, jid)
        fp = os.path.join(job, "status.json")
        st = read_json(fp)
        digest_now = hashlib.sha256(json.dumps(m, sort_keys=True, ensure_ascii=False).encode()).hexdigest()
        if st and st.get("submitted") and st.get("by") and st.get("by") == self.device \
                and st.get("state") not in ("uploading", "cancelled"):
            if st.get("digest") == digest_now:
                return self.reply(200, {"ok": True, "state": st["state"], "again": True})
            return self.reply(409, {"error": "job already submitted"})
        images = m.get("images") or []
        plats = m.get("platforms") or {}
        text_only = images == [] and isinstance(plats, dict) and 0 < len(plats) and set(plats) <= ARTICLE_PLATFORMS \
            and all(isinstance(spec, dict) and spec.get("mode") == "article" for spec in plats.values())
        if not st and not text_only:
            with LOCK:
                shared = registry.one("SELECT id FROM publishers WHERE id<>? LIMIT 1", self.pub)
            if shared:
                return self.reply(404, {"error": "no such job"})
            return self.reply(409, {"error": "upload the images first"})
        if st and st.get("state") != "uploading":
            return self.reply(409, {"error": "upload the images first"})
        if not isinstance(plats, dict) or not plats or not set(plats) <= PLATFORMS or not all(isinstance(v, dict) or v is None for v in plats.values()):
            return self.reply(400, {"error": "bad platforms"})
        selected = {}
        for p, spec in plats.items():
            aid = (spec or {}).get("account", "default")
            if not valid_account(aid):
                return self.reply(400, {"error": "账号 ID 有误"})
            if aid != "default":
                if p not in MAC_PLATFORMS or spec.get("mode") == "live":
                    return self.reply(400, {"error": "手机 App 发布不能指定浏览器账号"})
                selected[p] = {"account": aid}
        # "video" mode (抖音, 小红书) posts files/video.mp4; every other platform posts the images.
        video = {k for k, v in plats.items() if (v or {}).get("mode") == "video"}
        if not video <= VIDEO_PLATFORMS or any((plats[k] or {}).get("video", VIDEO) != VIDEO for k in video):
            return self.reply(400, {"error": "bad video platform"})
        if video and not os.path.isfile(os.path.join(job, "files", VIDEO)):
            return self.reply(400, {"error": "missing video"})
        # A video platform may name the cover the phone sent (only cover.jpg, only with a video, and it must be there).
        covered = {k for k, v in plats.items() if (v or {}).get("cover") is not None}
        if not covered <= video or any(plats[k]["cover"] != COVER for k in covered):
            return self.reply(400, {"error": "bad cover"})
        if covered and not os.path.isfile(os.path.join(job, "files", COVER)):
            return self.reply(400, {"error": "missing cover"})
        need_images = not text_only and bool(set(plats) - video)
        if not isinstance(images, list) or len(images) > 35 or not all(isinstance(i, str) and FILE_RE.match(i) for i in images) \
                or (need_images and not images):
            return self.reply(400, {"error": "bad image list"})
        if not all(os.path.isfile(os.path.join(job, "files", i)) for i in images):
            return self.reply(400, {"error": "missing images"})
        # "article" mode (X and 公众号 only): the manifest carries the article itself, its photos are the job's NN.jpg.
        article = {k for k, v in plats.items() if (v or {}).get("mode") == "article"}
        art = None
        if article:
            art = clean_article(m.get("article"), images)
            if not article <= ARTICLE_PLATFORMS or art is None:
                return self.reply(400, {"error": "bad article"})
        # "live" mode (小红书, 朋友圈) posts the first `count` images through the app on a phone or iPad (at most as many
        # as the platform takes); `live` lists the NN.mov paired with an NN.jpg among them. Images without a video go as
        # plain photos.
        live = {}
        for k, v in plats.items():
            v = v or {}
            if v.get("mode") != "live":
                continue
            count = count_of(v, len(images))
            if k not in LIVE_PLATFORMS or count is None or count > min(MAX_LIVE_IMAGES, MAX_IMAGES[k]):
                return self.reply(400, {"error": "bad live platform"})
            names = v.get("live")
            if not isinstance(names, list) or not names or len(names) != len(set(map(str, names))) \
                    or not all(isinstance(n, str) and LIVE_RE.match(n) and n[:2] + ".jpg" in images[:count] for n in names):
                return self.reply(400, {"error": "bad live list"})
            if not all(os.path.isfile(os.path.join(job, "files", n)) for n in names):
                return self.reply(400, {"error": "missing live videos"})
            live[k] = {"mode": "live", "count": count, "live": sorted(names, key=lambda n: images.index(n[:2] + ".jpg"))}
        music = {}
        for k, v in plats.items():
            want = (v or {}).get("music")
            if want is None:
                continue
            if k != "dy" or k in video or k in live or not isinstance(want, dict):
                return self.reply(400, {"error": "bad music"})
            name = want.get("name")
            if want.get("recommend") is True and name is None:
                music[k] = {"recommend": True}
            elif isinstance(name, str) and name.strip() and len(name) <= 60 and "recommend" not in want:
                music[k] = {"name": name.strip()}
            else:
                return self.reply(400, {"error": "bad music"})
        album = {}
        for k, v in plats.items():
            a = (v or {}).get("album")
            if a is None:
                continue
            if k not in ALBUM_PLATFORMS or k in video or k in music or not isinstance(a, dict) or a.get("music") != MUSIC:
                return self.reply(400, {"error": "bad album"})
            if not os.path.isfile(os.path.join(job, "files", MUSIC)):
                return self.reply(400, {"error": "missing music"})
            title, sec = a.get("title"), a.get("seconds")
            album[k] = {"music": MUSIC, **({"title": title.strip()[:80]} if isinstance(title, str) and title.strip() else {}),
                        **({"seconds": float(sec)} if type(sec) in (int, float) and 0 < sec < 36000 else {})}
        for k, v in plats.items():
            vis = (v or {}).get("visibility", "public")
            if vis not in VISIBILITY:
                return self.reply(400, {"error": "bad visibility"})
            if "suggest" in (v or {}) and not isinstance(v["suggest"], bool):
                return self.reply(400, {"error": "bad suggest"})
            if k == "bili" and ((v or {}).get("mode", "images") not in ("images", "video")
                                or (k not in video and count_of(v or {}, len(images)) is None)):
                return self.reply(400, {"error": "bad bili mode or image count"})
            if (v or {}).get("mode") == "article" and (k not in ARTICLE_PLATFORMS or art is None):
                return self.reply(400, {"error": "bad article"})
            if k == "mo" and ((v or {}).get("mode", "images") not in ("images", "live") or not images):
                return self.reply(400, {"error": "朋友圈 takes images only"})
            if k in VIDEO_ONLY and k not in video:
                return self.reply(400, {"error": "视频号 takes a video only"})
        if m.get("confirm") is not True:
            return self.reply(400, {"error": "not confirmed"})
        sched = m.get("schedule")
        when = parse_time(sched) if sched else None
        if sched and when is None:
            return self.reply(400, {"error": "定时时间无法识别"})
        # An hour's leeway for a phone's clock: the app offers at most 7 days ahead.
        if when and when - time.time() > SCHEDULE_AHEAD + 3600:
            return self.reply(400, {"error": "定时最多只能定在 7 天以内，请改一个近一点的时间"})
        manifest = {
            "id": jid,
            "project": str(m.get("project", ""))[:80],
            "collection": str(m.get("collection", ""))[:80],
            "title": str(m.get("title", ""))[:100],
            "body": str(m.get("body", ""))[:2000],
            "tags": [str(t)[:30] for t in (m.get("tags") or [])][:10],
            "place": str(m.get("place") or "").strip()[:60],
            "images": images,
            **({"article": art} if art is not None else {}),
            "platforms": {k: dict(({"mode": "video", "video": VIDEO, **({"cover": COVER} if k in covered else {})} if k in video else live[k] if k in live else
                                   {"mode": "article"} if k in article else
                                   {"count": min(int((v or {}).get("count") or len(images)), len(images), MAX_IMAGES[k]),
                                    "mode": "images", **({"music": music[k]} if k in music else {})}),
                                  **selected.get(k, {}),
                                  **({"visibility": (v or {})["visibility"]}
                                     if (v or {}).get("visibility", "public") != "public" else {}),
                                  **({"suggest": False} if k in ("xhs", "dy") and (v or {}).get("suggest") is False else {}),
                                  **({"album": album[k]} if k in album else {}))
                          for k, v in plats.items()},
            "schedule": sched if when else None,
            "dry": m.get("dry") is True,
        }
        state = "scheduled" if when and when > time.time() else "queued"
        with LOCK:
            st = read_json(fp)
            if (st and st.get("state") != "uploading") or (not st and not text_only):
                return self.reply(409, {"error": "job already submitted"})
            if self.device_revoked():
                return self.reply(401, {"error": "revoked"})
            for item in read_json(self.worker, {}).get("removals", []):
                if item["expires"] > time.time() and selected.get(item["platform"], {}).get("account") == item["account"]:
                    return self.reply(409, {"error": "所选账号已移除"})
            if not st:
                os.makedirs(job, exist_ok=True)
                st = {"id": jid, "created": now()}
            # An image or single-PUT video job may still have an abandoned multipart upload.
            clear_parts(job)
            # Each current app job holds one platform. Older clients can batch different routes.
            specs = manifest["platforms"]
            platform = next(iter(specs)) if len(specs) == 1 else None
            capabilities = read_json(self.worker, {}).get("capabilities", [])
            native = state == "scheduled" and "nativeSchedule" in capabilities and (
                platform == "wx" and "wxNativeSchedule" in capabilities and specs[platform]["mode"] in ("article", "images") or
                platform in ("xhs", "dy", "sph", "x") and specs[platform]["mode"] in ("video", "images")
                or platform == "bili" and specs[platform]["mode"] == "video")
            if native:
                manifest["nativeSchedule"] = sched
                st["nativeSchedule"] = True
            write_json(os.path.join(job, "manifest.json"), manifest)
            st.update({"by": self.device, "digest": digest_now, "state": state, "submitted": now(), "schedule": manifest["schedule"],
                       "platforms": {k: {"state": state, **selected.get(k, {})} for k in plats},
                       "needs": (["cover"] if covered else []) + (["account"] if selected else []) + (["bili"] if "bili" in plats else [])
                                + (["xhs:album"] if album else [])})
            if native:
                st["needs"].append("nativeSchedule")
                if platform == "wx":
                    st["needs"].append("wxNativeSchedule")
                st["platforms"][platform]["message"] = "平台定时 · 等发布机填写定时时间"
            write_json(fp, st)
        return self.reply(200, {"ok": True, "state": state})

    def with_queue(self, jid, st, w):
        """The job as its phone reads it, with where it stands in this 发布机's queue:
        `ahead`, how many jobs of any device will be done before it (never which; a phone shows only its own), while it has not
        started; `doing`, what the 发布机 is doing with it, once it has. Not kept: worked out at each read."""
        out = dict(st)
        out.pop("verifySubmission", None)
        if st.get("state") not in ("queued", "scheduled", "claimed"):
            return out
        if st["state"] == "claimed" and w.get("name"):
            out["worker"] = w["name"]
        started = any(v.get("state") in ("running", "done", "failed", "needs_user") for v in st.get("platforms", {}).values())
        d = w.get("doing") if w.get("busy") else None
        if st["state"] == "claimed" and isinstance(d, dict) and d.get("job") == jid and d.get("step") in ("fetch", "run"):
            out["doing"] = {k: d[k] for k in ("step", "dry", "percent", "platform") if k in d}
        if started or out.get("doing"):
            return out
        if st["state"] == "scheduled":
            return out
        mine = st.get("submitted", "")
        ahead = 0
        for other in os.listdir(self.jobs):
            if other == jid:
                continue
            o = read_json(os.path.join(self.jobs, other, "status.json"))
            if not o or (o.get("submitted") or "") >= mine or not o.get("submitted"):
                continue
            if o.get("state") == "queued" or (o.get("state") == "claimed" and any(
                    v.get("state") in ("queued", "running") for v in o.get("platforms", {}).values())):
                ahead += 1
        out["ahead"] = ahead
        return out

    def claim(self, can=frozenset()):
        with LOCK:
            if not os.path.isdir(self.jobs):
                return self.reply(204)
            # A returning worker cannot revive overdue jobs by claiming first: they are settled with the contact before
            # this one, then the claim counts as contact (once it has identified itself in a heartbeat).
            self.contact()
            seen = read_json(self.worker, {}).get("seen") or 0
            best = None
            for jid in os.listdir(self.jobs):
                st = read_json(os.path.join(self.jobs, jid, "status.json"))
                if not st or st.get("state") not in ("queued", "scheduled"):
                    continue
                if expire(st, seen):
                    write_json(os.path.join(self.jobs, jid, "status.json"), st)
                    continue
                if self.needs(jid, st) - set(can):
                    continue
                when = parse_time(st.get("schedule")) if st.get("schedule") else None
                if when and when > time.time() and (not st.get("nativeSchedule") or st.get("verifySubmission")):
                    continue
                key = st.get("submitted", "")
                if best is None or key < best[0]:
                    best = (key, jid, st)
            if not best:
                return self.reply(204)
            _, jid, st = best
            st["state"] = "claimed"
            st["claimed"] = now()
            st.pop("progressed", None)
            manifest = read_json(os.path.join(self.jobs, jid, "manifest.json"))
            if st.get("verifySubmission"):
                manifest.pop("nativeSchedule", None)
                manifest["verifySubmission"] = st["verifySubmission"]
            for k, row in st["platforms"].items():
                if row["state"] == "failed":
                    del manifest["platforms"][k]
                else:
                    row["state"] = "queued"
            write_json(os.path.join(self.jobs, jid, "status.json"), st)
            w = read_json(self.worker, {}) or {}
            w["lastClaim"] = time.time()
            write_json(self.worker, w)
        return self.reply(200, manifest)

    def needs(self, jid, st):
        """What a Mac must be able to do to take the job: as noted at submit, and read from its manifest too (a job
        queued by a relay that noted nothing)."""
        need = set(st.get("needs") or [])
        m = read_json(os.path.join(self.jobs, jid, "manifest.json")) or {}
        if "bili" in (m.get("platforms") or {}):
            need.add("bili")
        if any(isinstance(v, dict) and v.get("cover") for v in (m.get("platforms") or {}).values()):
            need.add("cover")
        if any(isinstance(v, dict) and v.get("account", "default") != "default" for v in (m.get("platforms") or {}).values()):
            need.add("account")
        # A 音乐图集 only to a phone or iPad that says it posts one: one of before would post the photos without the song.
        if any(isinstance(v, dict) and v.get("album") for v in (m.get("platforms") or {}).values()):
            need.add("xhs:album")
        return need

    def claim_caption(self):
        with LOCK:
            self.contact()
            if not os.path.isdir(self.caps):
                return self.reply(204)
            for name in sorted(os.listdir(self.caps)):
                fp = os.path.join(self.caps, name)
                c = read_json(fp)
                if c and c.get("state") == "queued":
                    c["state"] = "running"
                    write_json(fp, c)
                    return self.reply(200, {"id": c["id"], "request": c["request"]})
        return self.reply(204)

    def update(self, jid, b):
        fp = os.path.join(self.jobs, jid, "status.json")
        with LOCK:
            self.contact()
            st = read_json(fp)
            if not st:
                return self.reply(404, {"error": "no such job"})
            # Taken back from the phone before the Mac started: the Mac must not publish it.
            if st.get("state") == "cancelled":
                return self.reply(409, {"error": "cancelled"})
            plat = b.get("platform")
            if plat in st.get("platforms", {}):
                state = b.get("state")
                if state == "awaiting_schedule":
                    # The platform may have accepted the click. From now on only its works list may be opened.
                    sub = b.get("submitted")
                    if not st.get("nativeSchedule") or not isinstance(sub, dict) or not isinstance(sub.get("at"), (int, float)) or not sub.get("at"):
                        return self.reply(400, {"error": "bad scheduled submission"})
                    if st.get("verifySubmission"):
                        return self.reply(200, {"ok": True})
                    if plat not in st.get("started", []):
                        return self.reply(409, {"error": "not started"})
                    st["verifySubmission"] = {k: sub[k] for k in ("at", "title", "body", "accountNumber", "accountName") if k in sub}
                    # Keep the publisher's note through the later works-list check, even after a restart.
                    note = str(sub.get("topicNote") or "")[:800]
                    if note:
                        st["verifySubmission"]["topicNote"] = note
                    st["state"] = "scheduled"
                    st["platforms"][plat].update(state="scheduled", message="平台定时 · 到点后核实是否发出" + note)
                    write_json(fp, st)
                    return self.reply(200, {"ok": True})
                if state not in ("running", "done", "failed", "needs_user", "queued"):
                    return self.reply(400, {"error": "bad state"})
                phase = b.get("phase") if b.get("phase") in ("submitted", "verifying") else None
                if state == "running" and not phase:
                    phase = st["platforms"][plat].get("phase")  # a later word of a platform already sent keeps that
                if (st.get("cancelRequested") and state == "running" and not phase
                        and st["platforms"][plat].get("state") == "queued"):
                    # Asked to stop while the Mac was on an earlier platform: this one is not begun, so it is given back.
                    st["platforms"][plat] = {"state": "failed", "message": "已撤回"}
                    st["progressed"] = now()
                    end_cancelled(fp, st)
                    write_json(fp, st)
                    return self.reply(409, {"error": "cancelled"})
                started = st.setdefault("started", [])
                if state in ("running", "queued"):
                    if st.get("state") != "claimed" or st["platforms"][plat].get("state") not in ("queued", "running"):
                        return self.reply(409, {"error": "expired"})
                    if state == "running" and plat not in started:
                        started.append(plat)
                elif st.get("state") != "claimed" and plat not in started:
                    # A late result is taken for a platform that did start here (it corrects 「没了回音」), not for one
                    # that never did.
                    return self.reply(409, {"error": "expired"})
                scan_was = st["platforms"][plat].get("scan")
                entry = {"state": state}
                if "account" in st["platforms"][plat]:
                    entry["account"] = st["platforms"][plat]["account"]
                if state == "running" and isinstance(b.get("scan"), str):
                    png = decode_image(b["scan"], SCAN_LIMIT)
                    if not png.startswith(b"\x89PNG"):
                        return self.reply(400, {"error": "bad scan"})
                    write_scan(self.jobs, jid, plat, png)
                    entry["scan"] = time.time()
                elif scan_was:
                    remove_scan(self.jobs, jid, plat)
                if b.get("message"):
                    entry["message"] = str(b["message"])[:1024]
                if state in ("done", "needs_user", "failed") and st.get("verifySubmission"):
                    note = st["verifySubmission"].get("topicNote")
                    if note:
                        entry["message"] = entry.get("message", "")[:200] + note
                if b.get("url"):
                    entry["url"] = str(b["url"])[:300]
                if phase and state == "running":
                    # 已点发布 / 作品后台核实: from here it cannot be taken back (the phone says 已经发出，取消不了).
                    entry["phase"] = phase
                st["platforms"][plat] = entry
                st["progressed"] = now()
            end_cancelled(fp, st)
            write_json(fp, st)
        return self.reply(200, {"ok": True})


def prepare_root(root):
    for name in ("jobs", "captions"):
        os.makedirs(os.path.join(root, name), exist_ok=True)


def recent_instances(w, t):
    return {k: v for k, v in w.get("instances", {}).items() if t - v <= 180}


def expire_jobs(root, seen):
    for fp in job_statuses(root):
        st = read_json(fp)
        if expire(st, seen):
            write_json(fp, st)


def unclaimed(st, t):
    """A job due for 2 days that its 发布机 never took (one that is online but cannot post it; offline it would have failed
    after 30 minutes): failed, so no 发布机 takes it once its files are gone. Hold LOCK."""
    if not st or st.get("state") not in ("queued", "scheduled"):
        return False
    due = parse_time(st.get("schedule") or st.get("submitted"))
    if due is None or t - due <= UNCLAIMED_LIMIT:
        return False
    for v in st.get("platforms", {}).values():
        if v.get("state") not in ("done", "failed", "needs_user"):
            if st.get("verifySubmission"):
                v.update(state="needs_user", message="平台定时到点后没核实到，请到作品后台确认")
            else:
                v.update(state="failed", message="发布机 2 天都没来领这条，没发出去，可以重发")
    settle(st)
    return True


def mtime(path):
    try:
        return os.path.getmtime(path)
    except OSError:
        return 0


def clear_files(job, st):
    """Takes a job's files off the relay (what became of it stays). True when there were any; st then says when."""
    files = os.path.join(job, "files")
    had = os.path.isdir(files)
    shutil.rmtree(files, ignore_errors=True)
    clear_parts(job)
    if had:
        st["filesRemoved"] = now()
    return had


def tidy_job(fp, st, t):
    """Takes off the relay what a job no longer needs (FILES_AFTER_DONE and the rest). Hold LOCK."""
    job = os.path.dirname(fp)
    state = st.get("state")
    if state == "uploading":
        # A whole file lands in files/, a part touches the job's own folder (upload()).
        if max(mtime(job), mtime(os.path.join(job, "files"))) < t - UPLOAD_LIMIT:
            shutil.rmtree(job, ignore_errors=True)
        return
    if state not in FINAL:
        return
    ended = parse_time(st.get("finished")) or mtime(fp)
    if ended < t - STATUS_KEPT:
        shutil.rmtree(job, ignore_errors=True)
    elif ended < t - (FILES_AFTER_FAILED if state == "failed" else FILES_AFTER_DONE) and clear_files(job, st):
        write_json(fp, st)


def janitor():
    interval = float(os.environ.get("PUBFLOW_JANITOR_S", "120"))
    while True:
        time.sleep(interval)
        t = time.time()
        try:
            USAGE.save()
            with LOCK, registry.db:
                registry.cleanup()
                for pub in LOGIN_SESSIONS:
                    login_sessions(pub)
                for row in registry.db.execute("SELECT id FROM publishers"):
                    root = registry.root(row["id"])
                    path = os.path.join(root, "worker.json")
                    worker = read_json(path, {})
                    pending = [r for r in worker.get("removals", []) if r["expires"] > t]
                    if pending != worker.get("removals", []):
                        worker["removals"] = pending
                        write_json(path, worker)
                    seen = worker.get("seen", 0)
                    for fp in job_statuses(root):
                        st = read_json(fp, {})
                        if expire(st, seen):
                            write_json(fp, st)
                        elif unclaimed(st, t):
                            clear_files(os.path.dirname(fp), st)
                            write_json(fp, st)
                        tidy_job(fp, st, t)
                    for entry in os.scandir(os.path.join(root, "captions")):
                        if entry.stat().st_mtime < t - 86400:
                            os.remove(entry.path)
                        else:
                            c = read_json(entry.path)
                            if expire_caption(c):
                                write_json(entry.path, c)
                for entry in os.scandir(INSTALL):
                    meta = read_json(os.path.join(entry.path, "meta.json"))
                    if meta and t - meta.get("created", 0) > INSTALL_TTL:
                        shutil.rmtree(entry.path, ignore_errors=True)
            if space_hub is not None:
                space_hub.cleanup()
        except OSError as e:
            print("cleanup failed:", e.strerror, flush=True)


LAN_MAX = int(os.environ.get("PUBFLOW_RELAY_LAN_MAX", "32"))
LAN_MAX_PER_SOURCE = int(os.environ.get("PUBFLOW_RELAY_LAN_MAX_PER_SOURCE", "8"))
HANDSHAKE_S = 10
HEADERS_S = float(os.environ.get("PUBFLOW_RELAY_LAN_HEADERS_S", "15"))


class LanHandler(Handler):
    # One that goes quiet mid-body is let go instead of holding its thread.
    timeout = 120

    def handle_one_request(self):
        self.server.expect(self.connection, HEADERS_S)
        try:
            super().handle_one_request()
        finally:
            self.server.done_waiting(self.connection)

    def parse_request(self):
        if not super().parse_request():
            return False
        path, parts = self.route()
        if parts and parts[0] == "install":
            self.close_connection = True
            self.reply(404, {"error": "not found"})
            return False
        if path == "lan":
            self.close_connection = True
            self.reply(403, {"error": "forbidden"})
            return False

        result = len(parts) == 3 and parts[0] == "pairings" and parts[2] == "result"
        public = ((self.command == "GET" and path == "health") or
                  (self.command == "POST" and (path == "pairings/claim" or result)))
        # One lookup per request, including on persistent connections and public routes with a bearer.
        self.lan_identity = super().identity()
        if public and self.lan_identity is None:
            self.server.expect(self.connection, HEADERS_S)
            return True
        if parts and parts[0] == "space":
            self.server.done_waiting(self.connection)
            return True
        if not self.auth("device"):
            return False
        # A phone of this 发布机's: its body (an upload) goes by the idle timeout.
        self.server.done_waiting(self.connection)
        if LAN_WHOLE_FILES and len(parts) >= 5 and parts[0] == "jobs" and parts[2] == "files" and parts[4] in ("parts", "complete"):
            self.close_connection = True
            self.reply(404, {"error": "not found"})
            return False
        return True

    def reply(self, code, body=None, *args, **kwargs):
        # The path read here, not by route(): that clears who asked.
        if LAN_WHOLE_FILES and isinstance(body, dict) and "upload" in body and self.path.split("?")[0].rstrip("/") == "/api/worker":
            body = {k: v for k, v in body.items() if k != "upload"}
        return super().reply(code, body, *args, **kwargs)

    def identity(self):
        return self.lan_identity

    def source_ip(self):
        return self.client_address[0]

    def body_in(self):
        return self.server.finish_waiting(self.connection)


class LanServer(ThreadingHTTPServer):
    def __init__(self, port, cert, key):
        self.tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        self.tls.minimum_version = ssl.TLSVersion.TLSv1_2
        self.tls.load_cert_chain(cert, key)
        self.host = os.environ.get("PUBFLOW_RELAY_LAN_HOST") or (
            subprocess.check_output(["/usr/sbin/scutil", "--get", "LocalHostName"], text=True).strip() + ".local")
        self.slots = threading.BoundedSemaphore(LAN_MAX)
        self.guard = threading.Lock()
        self.by_source = {}
        self.deadlines = {}
        self.cut = set()  # connections the watchdog cut, until they end
        super().__init__((os.environ.get("PUBFLOW_RELAY_LAN_BIND", "0.0.0.0"), port), LanHandler)
        threading.Thread(target=self.watch, daemon=True).start()

    def process_request(self, request, client_address):
        # Turned away before any thread is made for it: the 127.0.0.1 entry (heartbeats, claims) keeps its own.
        ip = client_address[0]
        with self.guard:
            taken = self.by_source.get(ip, 0)
            if taken >= LAN_MAX_PER_SOURCE or not self.slots.acquire(blocking=False):
                full = True
            else:
                full = False
                self.by_source[ip] = taken + 1
        if full:
            self.shutdown_request(request)
            return
        try:
            super().process_request(request, client_address)
        except Exception:
            self.release(ip)
            raise

    def release(self, ip):
        with self.guard:
            left = self.by_source.get(ip, 1) - 1
            if left > 0:
                self.by_source[ip] = left
            else:
                self.by_source.pop(ip, None)
        self.slots.release()

    def process_request_thread(self, request, client_address):
        # Wrap the accepted socket in this thread; the HTTP server then handles and
        # shuts down the TLS socket (including a half-close after an early rejection).
        try:
            request.settimeout(HANDSHAKE_S)
            try:
                tls = self.tls.wrap_socket(request, server_side=True, do_handshake_on_connect=False)
            except OSError:
                request.close()
                return
            try:
                self.expect(tls, HANDSHAKE_S)
                try:
                    tls.do_handshake()
                except OSError:
                    tls.close()
                    return  # Closed, timed out, cut or rejected during the handshake.
                finally:
                    self.done_waiting(tls)
                tls.settimeout(None)
                super().process_request_thread(tls, client_address)
            finally:
                # Whatever happened to it, nothing of this connection stays behind.
                with self.guard:
                    self.deadlines.pop(tls, None)
                    self.cut.discard(tls)
        finally:
            self.release(client_address[0])

    def expect(self, sock, seconds):
        with self.guard:
            self.deadlines[sock] = time.monotonic() + seconds

    def done_waiting(self, sock):
        with self.guard:
            self.deadlines.pop(sock, None)

    def finish_waiting(self, sock):
        """A request's body is in: its deadline taken off under the lock the watchdog cuts with. False when the time ran
        out first: cut now (or already), and the call changes nothing (no code claimed, no token handed over)."""
        with self.guard:
            if sock in self.cut:
                return False
            t = self.deadlines.pop(sock, None)
            if t is None or t > time.monotonic():
                return True
            self.cut.add(sock)
            try:
                socket.socket.shutdown(sock, socket.SHUT_RDWR)
            except OSError:
                pass
            return False

    def watch(self):
        """Cuts a connection whose handshake or headers are late: a per-read timeout alone lets one that sends a byte
        now and then hold on for ever."""
        while True:
            time.sleep(0.5)
            now = time.monotonic()
            # Cut while holding the lock: a connection whose deadline is taken off (it moved on to its body) is either
            # cut before that, or not at all.
            with self.guard:
                for s in [s for s, t in self.deadlines.items() if t <= now]:
                    del self.deadlines[s]
                    self.cut.add(s)
                    try:
                        socket.socket.shutdown(s, socket.SHUT_RDWR)  # the plain socket's: an SSLSocket's drops its TLS state
                    except OSError:
                        pass

    def handle_error(self, request, client_address):
        # Cut, reset or a bad handshake from someone on the network: a line, not a traceback each time.
        print("lan connection from %s ended: %s" % (client_address[0], sys.exc_info()[1]), flush=True)


def stop_advertisement(proc):
    proc.terminate()
    try:
        proc.wait(timeout=2)
    except subprocess.TimeoutExpired:
        proc.kill()
        proc.wait()


def bonjour_pid_file():
    return os.path.join(DATA, "bonjour.pid")


def clear_old_advertisement(owner):
    """The dns-sd this relay left when it was killed outright still says it is here: stopped before saying it again.
    Only its own: recorded in its data folder, and only while that process is still a dns-sd saying _oneflow._tcp for
    this relay's 发布机 (matching by port alone reached another relay's, and a
    process id can be reused)."""
    try:
        with open(bonjour_pid_file()) as f:
            pid = int(f.read().strip())
    except (OSError, ValueError):
        return
    try:
        command = subprocess.run(["/bin/ps", "-o", "command=", "-p", str(pid)], capture_output=True, text=True,
                                 timeout=5).stdout.strip()
    except (OSError, subprocess.SubprocessError):
        command = ""
    if command.startswith("/usr/bin/dns-sd -R ") and " _oneflow._tcp local " in command and (" pub=%s " % owner) in command:
        try:
            os.kill(pid, signal.SIGTERM)
        except OSError:
            pass
    try:
        os.unlink(bonjour_pid_file())
    except OSError:
        pass


def advertise(lan, stopped):
    port = str(lan.server_port)
    txt = ["v=1", "pub=" + registry.owner, "host=" + lan.host, "port=" + port, "pin=" + registry.pin, "kind=" + mac_kind()]
    clear_old_advertisement(registry.owner)
    while not stopped.is_set():
        with LOCK:
            owner_name = registry.publisher(registry.owner)["name"]
        name = label(owner_name, "发布机")
        try:
            proc = subprocess.Popen(["/usr/bin/dns-sd", "-R", name, "_oneflow._tcp", "local", port, *txt],
                                    stdout=subprocess.DEVNULL)
        except OSError as exc:
            print(f"Bonjour registration failed: {exc}", flush=True)
        else:
            try:
                write_json(bonjour_pid_file(), proc.pid)
            except OSError:
                pass
            try:
                while not stopped.wait(1):
                    if proc.poll() is not None:
                        print(f"Bonjour registration exited ({proc.returncode})", flush=True)
                        break
                    with LOCK:
                        if registry.publisher(registry.owner)["name"] != owner_name:
                            break  # Heartbeat renamed the publisher; register its current name.
            finally:
                stop_advertisement(proc)
                try:
                    os.unlink(bonjour_pid_file())
                except OSError:
                    pass
        stopped.wait(3)


if __name__ == "__main__":
    with open(os.path.join(CRED, "tokens.json"), encoding="utf-8") as f:
        HASHES = json.load(f)
    # Acquire the listening port before recovering any unfinished handoffs or uploads.
    srv = ThreadingHTTPServer(("127.0.0.1", PORT), Handler)
    lan = LanServer(int(LAN_PORT), TLS_CERT, TLS_KEY) if LAN_PORT is not None else None
    srv.lan_url = f"https://{lan.host}:{lan.server_port}/api/" if lan else None
    os.makedirs(DATA, exist_ok=True)
    registry = Registry(certificate_pin(TLS_CERT) if TLS_CERT else None)
    space_hub = None
    _space_path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "space.py")
    if os.path.isfile(_space_path):
        _spec = importlib.util.spec_from_file_location("pubflow_space", _space_path)
        _smod = importlib.util.module_from_spec(_spec)
        _spec.loader.exec_module(_smod)
        space_hub = _smod.SpaceHub(DATA, registry, LOCK)
    for row in registry.db.execute("SELECT id FROM publishers"):
        root = registry.root(row["id"])
        prepare_root(root)
        for entry in os.scandir(root):
            if entry.name.startswith(".upload-") and entry.is_file():
                os.unlink(entry.path)
    os.makedirs(INSTALL, exist_ok=True)
    USAGE.load()
    threading.Thread(target=janitor, daemon=True).start()
    print("pubflow relay on 127.0.0.1:%d" % PORT, flush=True)
    stopped = threading.Event()
    for sig in (signal.SIGTERM, signal.SIGINT):
        signal.signal(sig, lambda *_: stopped.set())
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    if lan is not None:
        threading.Thread(target=lan.serve_forever, daemon=True).start()
    if lan is not None and os.environ.get("PUBFLOW_RELAY_BONJOUR") == "1":
        advertise(lan, stopped)
    else:
        stopped.wait()
    USAGE.save()  # what was moved since the janitor last saved still counts after a restart
