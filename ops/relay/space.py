#!/usr/bin/env python3
"""Cross-device project Space extension for PubFlow relay.

Loaded modularly by relay.py for /api/space/* routes. Standard library only.
- Existing publishers, devices, pairings, jobs, and tokens remain untouched.
- Project catalogs and packed 32-thumbnail .pfpack bundles persist on the relay.
- Full-size previews, originals, video proxies, and temporary assets are deleted
  immediately upon client retrieval (with short TTL fallback for abandoned ones).
"""
import base64
import calendar
import errno
import gzip
import hashlib
import hmac
import json
import os
import re
import secrets
import shutil
import struct
import tempfile
import threading
import time
import urllib.parse
import urllib.request
import zlib

SPACE_ID_RE = re.compile(r"^[a-z0-9_-]{4,64}$")
PROJECT_ID_RE = re.compile(r"^[A-Za-z0-9_-]{8,64}$")
SHA256_RE = re.compile(r"^[0-9a-f]{64}$")
SAFE_ITEM_RE = re.compile(r"^[^\x00-\x1f\x7f\\]{1,180}$")


def _valid_item_id(item_id):
    return (
        isinstance(item_id, str)
        and bool(SAFE_ITEM_RE.fullmatch(item_id))
        and not item_id.startswith("/")
        and ".." not in item_id
    )


def _moves(method, parts):
    """Whether a request moves files: "up" (thumbnails, 水印, assets, an original handed over, a post's files sent to
    another 发布机, or asking a device for an original), "down" (taking any of them, a project's catalog or the 水印 list),
    or None (the project list, status, heartbeats). Past the month a request with a body over relay.SMALL_BODY counts as
    "up" whatever it is (handle())."""
    if not parts:
        return None
    if parts[0] == "relay":
        return "up" if method == "PUT" else "down" if method == "GET" and "files" in parts else None
    if method == "PUT":
        return None if parts[0] == "projects" and len(parts) == 2 else "up"
    if method == "POST":
        return "up" if parts == ["media", "request"] else None
    if method == "GET" and (parts[0] in ("media", "markfiles", "assets", "marks") or (parts[0] == "transfers" and len(parts) == 2)
                            or (parts[0] == "projects" and len(parts) >= 2)):
        return "down"
    return None

MAX_CATALOG_BYTES = 16 * 1024 * 1024
MAX_BUNDLE_BYTES = 6 * 1024 * 1024
MAX_ASSET_BYTES = 50 * 1024 * 1024
MAX_TRANSFER_PART = 64 * 1024 * 1024
MAX_TRANSFER_TOTAL = 4 * 1024 ** 3
PFPACK_MAGIC = b"PFTH"

ONLINE_WINDOW_S = float(os.environ.get("PUBFLOW_SPACE_ONLINE_S", "120"))
TRANSFER_TTL_S = float(os.environ.get("PUBFLOW_TRANSFER_TTL_S", "900"))
ASSET_TTL_S = float(os.environ.get("PUBFLOW_ASSET_TTL_S", "1800"))
PULL_WAIT_MAX_S = 55.0
RENDEZVOUS_WAIT_S = float(os.environ.get("PUBFLOW_RENDEZVOUS_WAIT_S", "45"))
MUTATE_WAIT_S = float(os.environ.get("PUBFLOW_MUTATE_WAIT_S", "8"))
# Long-term storage (projects, 我的水印, commands under spaces/<id>/): each space's own limit (not the owner's), and what
# the whole disk keeps free for everything else. Temporary files (transfers, assets) only keep DISK_RESERVE free, as
# relay.py does for a post's files, so posts go on when long-term storage has filled the disk to its floor.
# Unset (every relay but the official one): no limit and no floor.
STORE_LIMIT = float(os.environ.get("PUBFLOW_SPACE_STORE_MB") or 0) * 1e6
DISK_FLOOR = float(os.environ.get("PUBFLOW_DISK_FLOOR_GB") or 0) * 1e9
DISK_RESERVE = 1024 ** 3
LONG_TERM = ("projects", "marks", "commands")
# What one device keeps waiting at once (pull/wait): one is normal, a few cover a restart; more only hold threads.
PULLS_PER_MEMBER = 3

# Signing in with Apple. Off unless PUBFLOW_APPLE_AUDIENCES names the App's bundle ids or
# PUBFLOW_APPLE_SERVICES_ID the Mac's web sign-in: then an Apple account that has a space here signs in to it. A space
# for one that has none only with PUBFLOW_SIGNUPS=open, within the limits below (one Apple account, one space).
APPLE_ISSUER = "https://appleid.apple.com"
APPLE_KEYS_URL = os.environ.get("PUBFLOW_APPLE_KEYS_URL", "https://appleid.apple.com/auth/keys")
APPLE_AUTHORIZE_URL = os.environ.get("PUBFLOW_APPLE_AUTHORIZE_URL", "https://appleid.apple.com/auth/authorize")
APPLE_AUDIENCES = frozenset(filter(None, (os.environ.get("PUBFLOW_APPLE_AUDIENCES") or "").split(",")))
APPLE_SERVICES_ID = os.environ.get("PUBFLOW_APPLE_SERVICES_ID") or ""
APP_SCHEME = os.environ.get("PUBFLOW_APP_SCHEME") or "oneflow"
SIGNUPS = os.environ.get("PUBFLOW_SIGNUPS") == "open"
SIGNUPS_PER_SOURCE_DAY = int(os.environ.get("PUBFLOW_SIGNUPS_PER_SOURCE_DAY") or 20)
SIGNUPS_PER_DAY = int(os.environ.get("PUBFLOW_SIGNUPS_PER_DAY") or 200)
SPACES_MAX = int(os.environ.get("PUBFLOW_SPACES_MAX") or 300)
PUBLISHERS_PER_SPACE = 10
MEMBERS_PER_SPACE = 50
KINDS = ("macmini", "macbook", "imac", "mac", "ipad", "iphone")
SHA256_INFO = bytes.fromhex("3031300d060960864801650304020105000420")  # PKCS#1 v1.5 DigestInfo for SHA-256
_apple_keys = {"at": 0.0, "tried": 0.0, "keys": {}}


def _b64url(s):
    return base64.urlsafe_b64decode(s + "=" * (-len(s) % 4))


def _apple_key(kid):
    """Apple's public key `kid` as (n, e). The list is kept 6 hours; a key not in it fetches it again, once a minute
    at most."""
    c, t = _apple_keys, time.time()
    if t - c["at"] > 6 * 3600 or (kid not in c["keys"] and t - c["tried"] > 60):
        c["tried"] = t
        try:
            with urllib.request.urlopen(APPLE_KEYS_URL, timeout=10) as r:
                keys = json.loads(r.read(1 << 20))["keys"]
            c["keys"] = {k["kid"]: (int.from_bytes(_b64url(k["n"]), "big"), int.from_bytes(_b64url(k["e"]), "big"))
                         for k in keys if k.get("kty") == "RSA"}
            c["at"] = t
        except (OSError, ValueError, KeyError, TypeError, AttributeError):
            pass
    return c["keys"].get(kid)


def apple_subject(token, audiences, nonce):
    """The Apple account (`sub`) an Apple identity token names, when Apple signed it for one of `audiences` with this
    `nonce` and it is still good; otherwise None."""
    try:
        head, body, sig = token.split(".")
        h, claims, sig = json.loads(_b64url(head)), json.loads(_b64url(body)), _b64url(sig)
        key = h.get("alg") == "RS256" and _apple_key(h.get("kid"))
        if not key:
            return None
        n, e = key
        k = (n.bit_length() + 7) // 8
        s = int.from_bytes(sig, "big")
        info = SHA256_INFO + hashlib.sha256(f"{head}.{body}".encode()).digest()
        if len(sig) != k or s >= n or not hmac.compare_digest(
                pow(s, e, n).to_bytes(k, "big"), b"\x00\x01" + b"\xff" * (k - len(info) - 3) + b"\x00" + info):
            return None
        t = time.time()
        good = (claims.get("iss") == APPLE_ISSUER and claims.get("aud") in audiences
                and float(claims["exp"]) > t - 60 and float(claims["iat"]) < t + 300
                and hmac.compare_digest(str(claims.get("nonce", "")), nonce)
                and isinstance(claims.get("sub"), str) and claims["sub"])
        return claims["sub"] if good else None
    except (ValueError, TypeError, AttributeError, KeyError, UnicodeError):
        return None


PROJECTS_TABLE = """
CREATE TABLE IF NOT EXISTS space_projects(
    id TEXT NOT NULL,
    space TEXT NOT NULL,
    origin_member TEXT NOT NULL,
    name TEXT NOT NULL,
    revision INTEGER NOT NULL,
    item_count INTEGER NOT NULL,
    video_count INTEGER NOT NULL,
    collection_count INTEGER NOT NULL,
    draft_count INTEGER NOT NULL,
    cover_item TEXT,
    thumb_bundles INTEGER NOT NULL DEFAULT 0,
    volumes TEXT,
    updated REAL NOT NULL,
    deleted INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY(space, id)
);
"""


def _digest(value):
    return hashlib.sha256(value.encode()).hexdigest()


def _new_id(prefix):
    return prefix + secrets.token_hex(8)


MAX_MARKS_DOC_BYTES = 2 * 1024 * 1024
MAX_MARK_FILE_BYTES = 20 * 1024 * 1024
MARK_ID_RE = re.compile(r"^[A-Za-z0-9_-]{1,80}$")
MARK_FILE_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,119}$")
MAX_MARKS = 500
MAX_MARK_KITS = 20


def _ts(v):
    return float(v) if isinstance(v, (int, float)) and not isinstance(v, bool) and v == v and 0 <= v < 1e11 else 0.0


def _clean_marks_doc(raw):
    """What a device sent, kept only where it is well formed."""
    out = {"marks": {}, "removed": {}, "files": {}, "kits": {}}
    if not isinstance(raw, dict):
        return out
    marks = raw.get("marks")
    if isinstance(marks, dict):
        for mid, e in list(marks.items())[:MAX_MARKS]:
            if isinstance(mid, str) and MARK_ID_RE.fullmatch(mid) and isinstance(e, dict) and isinstance(e.get("saved"), dict):
                out["marks"][mid] = {"added": _ts(e.get("added")), "updated": _ts(e.get("updated")), "saved": e["saved"]}
    removed = raw.get("removed")
    if isinstance(removed, dict):
        for mid, t in list(removed.items())[:5000]:
            if isinstance(mid, str) and MARK_ID_RE.fullmatch(mid):
                out["removed"][mid] = _ts(t)
    files = raw.get("files")
    if isinstance(files, dict):
        for name, sha in list(files.items())[:2000]:
            if isinstance(name, str) and MARK_FILE_RE.fullmatch(name) and ".." not in name and isinstance(sha, str) and SHA256_RE.fullmatch(sha):
                out["files"][name] = sha
    kits = raw.get("kits")
    if isinstance(kits, dict):
        for kid, k in list(kits.items())[:MAX_MARK_KITS]:
            if not (isinstance(kid, str) and MARK_ID_RE.fullmatch(kid) and isinstance(k, dict) and isinstance(k.get("files"), dict)):
                continue
            kf = {n: h for n, h in k["files"].items()
                  if isinstance(n, str) and MARK_FILE_RE.fullmatch(n) and ".." not in n and isinstance(h, str) and SHA256_RE.fullmatch(h)}
            if "kit.json" in kf:
                out["kits"][kid] = {"updated": _ts(k.get("updated")), "files": kf}
    return out


def merge_marks(doc, incoming):
    """Merges what a device has into the Space's 我的水印. Nothing is lost by a device that is behind: each 我的水印 is
    kept by its id, the later change of it winning; one deleted stays deleted unless it was changed after (a tombstone
    with the time). Pictures and kits are added; a kit is replaced by a later one. Returns (merged, changed)."""
    inc = _clean_marks_doc(incoming)
    cur = _clean_marks_doc(doc)
    before = json.dumps(cur, sort_keys=True)
    for mid, e in inc["marks"].items():
        old = cur["marks"].get(mid)
        # `added`: when it was first seen anywhere (the list shows the newest first).
        adds = [a for a in (e["added"], old["added"] if old else 0.0) if a]
        if old is None or e["updated"] > old["updated"]:
            cur["marks"][mid] = {"added": min(adds) if adds else 0.0, "updated": e["updated"], "saved": e["saved"]}
        elif adds:
            old["added"] = min(adds)
    for mid, t in inc["removed"].items():
        if t > cur["removed"].get(mid, 0.0):
            cur["removed"][mid] = t
    for mid, t in cur["removed"].items():
        e = cur["marks"].get(mid)
        if e is not None and t >= e["updated"]:
            del cur["marks"][mid]
    for name, sha in inc["files"].items():
        cur["files"].setdefault(name, sha)
    for kid, k in inc["kits"].items():
        old = cur["kits"].get(kid)
        if old is None or (k["updated"] > old["updated"] and k["files"] != old["files"]):
            cur["kits"][kid] = k
    if len(cur["marks"]) > MAX_MARKS:
        keep = sorted(cur["marks"].items(), key=lambda kv: kv[1]["updated"], reverse=True)[:MAX_MARKS]
        cur["marks"] = dict(keep)
    changed = json.dumps(cur, sort_keys=True) != before
    cur["rev"] = int(doc.get("rev", 0)) if isinstance(doc, dict) and isinstance(doc.get("rev"), int) else 0
    if changed:
        cur["rev"] += 1
    return cur, changed


def _label(value, default="", limit=64):
    if not isinstance(value, str):
        return default
    return "".join(ch for ch in value if ch.isprintable()).strip()[:limit] or default


def _read_json(path, default=None):
    try:
        with open(path, encoding="utf-8") as f:
            return json.load(f)
    except (OSError, ValueError):
        return default


def _write_json(path, value, *, private=False):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = f"{path}.{secrets.token_hex(4)}.tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        if private:
            os.fchmod(f.fileno(), 0o600)
        json.dump(value, f, ensure_ascii=False)
    os.replace(tmp, path)


def _tree_bytes(path):
    total = 0
    for root, _, files in os.walk(path):
        for name in files:
            try:
                total += os.path.getsize(os.path.join(root, name))
            except OSError:
                pass
    return total


def _parse_pfpack(blob):
    """Validate a .pfpack bundle and return {item_id: (offset, length)}."""
    if len(blob) < 8 or blob[:4] != PFPACK_MAGIC:
        return None
    version, count = struct.unpack(">HH", blob[4:8])
    if version != 1 or count > 256:
        return None
    pos = 8
    index = {}
    for _ in range(count):
        if pos + 2 > len(blob):
            return None
        id_len = struct.unpack(">H", blob[pos:pos + 2])[0]
        pos += 2
        if id_len == 0 or pos + id_len + 4 > len(blob):
            return None
        try:
            item_id = blob[pos:pos + id_len].decode("utf-8")
        except UnicodeDecodeError:
            return None
        if not _valid_item_id(item_id):
            return None
        pos += id_len
        data_len = struct.unpack(">I", blob[pos:pos + 4])[0]
        pos += 4
        if data_len < 4 or pos + data_len > len(blob):
            return None
        if blob[pos:pos + 2] != b"\xff\xd8":
            return None
        index[item_id] = (pos, data_len)
        pos += data_len
    if pos != len(blob):
        return None
    return index


class SpaceHub:
    """Thread-safe Space state backed by relay.py's SQLite DB + filesystem."""

    def __init__(self, data_dir, registry, lock):
        self.data_dir = data_dir
        self.registry = registry
        self.lock = lock
        # Wakes the short waits on one transfer or mutation. A device's own pull/wait sleeps on its own condition
        # (pull_waits) so a heartbeat or a request for one device wakes that device only, not every device waiting.
        self.cond = threading.Condition(lock)
        self.pull_waits = {}    # member_id -> {"cond": Condition(lock), "n": pull/waits sleeping on it}
        self.pull_queues = {}   # origin_member_id -> [req_dict]
        self.pull_by_id = {}    # req_id -> req_dict
        self.transfers = {}     # tid -> transfer_dict
        self.assembling = set()
        self.member_heartbeat_s = {}  # member_id -> client-reported heartbeat interval (s)
        self.apple_waits = {}    # Mac sign-in started: state -> {"challenge", "nonce", "at"}
        self.apple_tickets = {}  # Mac sign-in done at Apple: ticket -> {"sub", "challenge", "at"}
        self.apple_nonces = {}   # nonces the App's own sign-ins used (each once): nonce -> time
        self._init_db()
        self.stored = self._measure()  # space_id -> bytes of long-term storage, kept up by each write and cleanup()

    DISABLED = {"error": "这个空间已被停用。", "code": "space_disabled"}

    def _init_db(self):
        with self.lock, self.registry.db:
            db = self.registry.db
            db.executescript("""
                CREATE TABLE IF NOT EXISTS space_accounts(
                    provider TEXT NOT NULL,
                    subject TEXT NOT NULL,
                    space TEXT NOT NULL UNIQUE,
                    created REAL NOT NULL,
                    PRIMARY KEY(provider, subject)
                );
                CREATE TABLE IF NOT EXISTS signups(
                    day TEXT NOT NULL,
                    source TEXT NOT NULL,
                    n INTEGER NOT NULL,
                    PRIMARY KEY(day, source)
                );
                CREATE TABLE IF NOT EXISTS spaces(
                    id TEXT PRIMARY KEY,
                    name TEXT NOT NULL,
                    created REAL NOT NULL
                );
                CREATE TABLE IF NOT EXISTS publisher_spaces(
                    publisher TEXT PRIMARY KEY,
                    space TEXT NOT NULL
                );
                CREATE TABLE IF NOT EXISTS space_members(
                    id TEXT PRIMARY KEY,
                    space TEXT NOT NULL,
                    name TEXT NOT NULL,
                    kind TEXT NOT NULL,
                    token_hash TEXT UNIQUE,
                    publisher_id TEXT,
                    device_id TEXT,
                    device_key TEXT,
                    shares_projects INTEGER NOT NULL DEFAULT 1,
                    lan_host TEXT,
                    lan_port INTEGER,
                    lan_pin TEXT,
                    volumes TEXT,
                    last_seen REAL,
                    offline_at REAL,
                    created REAL NOT NULL,
                    revoked INTEGER NOT NULL DEFAULT 0
                );
                CREATE INDEX IF NOT EXISTS idx_space_members_space ON space_members(space, revoked);
                CREATE TABLE IF NOT EXISTS space_invites(
                    id TEXT PRIMARY KEY,
                    space TEXT NOT NULL,
                    code_hash TEXT NOT NULL UNIQUE,
                    created REAL NOT NULL,
                    expires REAL NOT NULL,
                    state TEXT NOT NULL,
                    check_code TEXT,
                    poll_hash TEXT,
                    device_name TEXT,
                    device_kind TEXT,
                    member_id TEXT
                );
            """ + PROJECTS_TABLE + "CREATE INDEX IF NOT EXISTS idx_space_projects_space ON space_projects(space, deleted);")
            self._key_projects_by_space_locked()
            db.execute("CREATE TEMP TABLE IF NOT EXISTS space_invite_delivery(id TEXT PRIMARY KEY, token TEXT NOT NULL)")
            cols = {r["name"] for r in db.execute("PRAGMA table_info(spaces)")}
            if "lan_key" not in cols:
                db.execute("ALTER TABLE spaces ADD COLUMN lan_key TEXT")
            if "disabled" not in cols:
                db.execute("ALTER TABLE spaces ADD COLUMN disabled REAL")
            # A 交稿钥匙 a space member took for a 发布机 of its space (POST publishers/<id>/device) goes with that member.
            if "space_member" not in {r["name"] for r in db.execute("PRAGMA table_info(devices)")}:
                db.execute("ALTER TABLE devices ADD COLUMN space_member TEXT")
            # Apple accounts and sources are kept only as keyed hashes; the key never leaves this database.
            row = db.execute("SELECT value FROM meta WHERE key='account_salt'").fetchone()
            if not row:
                row = {"value": secrets.token_hex(32)}
                db.execute("INSERT INTO meta VALUES ('account_salt', ?)", (row["value"],))
            self.salt = bytes.fromhex(row["value"])
            row = db.execute("SELECT value FROM meta WHERE key='default_space'").fetchone()
            if row:
                self.default_space = row["value"]
            else:
                sid = "s_owner"
                db.execute("INSERT OR IGNORE INTO spaces(id,name,created,lan_key) VALUES (?,?,?,?)",
                           (sid, "我的设备", time.time(), secrets.token_hex(32)))
                db.execute("INSERT OR REPLACE INTO meta VALUES ('default_space',?)", (sid,))
                self.default_space = sid
            self._ensure_space_lan_key_locked(self.default_space)
            if not db.execute("SELECT 1 FROM meta WHERE key='publisher_spaces_recorded'").fetchone():
                db.execute("INSERT OR IGNORE INTO publisher_spaces SELECT id, ? FROM publishers", (self.default_space,))
                db.execute("INSERT INTO meta VALUES ('publisher_spaces_recorded', ?)", (str(time.time()),))
            db.execute("INSERT OR IGNORE INTO publisher_spaces VALUES (?,?)", (self.registry.owner, self.default_space))
            self._expire_invites_locked(restart=True)
        os.makedirs(self.space_root(self.default_space), exist_ok=True)

    def _key_projects_by_space_locked(self):
        """Projects used to be keyed by their id alone: a project with the same id from another space overwrote this
        one's row. Moved once to (space, id), every row kept."""
        db = self.registry.db
        cols = list(db.execute("PRAGMA table_info(space_projects)"))
        if sorted((r["pk"], r["name"]) for r in cols if r["pk"]) == [(1, "space"), (2, "id")]:
            return
        names = ",".join(r["name"] for r in cols)
        db.execute("BEGIN IMMEDIATE")
        db.execute("ALTER TABLE space_projects RENAME TO space_projects_by_id")
        db.execute(PROJECTS_TABLE)
        db.execute(f"INSERT INTO space_projects({names}) SELECT {names} FROM space_projects_by_id")
        db.execute("DROP TABLE space_projects_by_id")
        db.execute("CREATE INDEX IF NOT EXISTS idx_space_projects_space ON space_projects(space, deleted)")
        db.execute("INSERT OR REPLACE INTO meta VALUES ('projects_pk_space', ?)", (str(time.time()),))

    def _ensure_space_lan_key_locked(self, space_id):
        row = self.registry.db.execute("SELECT lan_key FROM spaces WHERE id=?", (space_id,)).fetchone()
        if row and row["lan_key"]:
            return row["lan_key"]
        key = secrets.token_hex(32)
        self.registry.db.execute("UPDATE spaces SET lan_key=? WHERE id=?", (key, space_id))
        return key

    def space_root(self, space_id):
        return os.path.join(self.data_dir, "spaces", space_id)

    def project_dir(self, space_id, pid):
        return os.path.join(self.space_root(space_id), "projects", pid)

    def transfer_dir(self, space_id, tid):
        return os.path.join(self.space_root(space_id), "transfers", tid)

    def command_path(self, space_id, cid):
        return os.path.join(self.space_root(space_id), "commands", cid + ".json")

    def asset_path(self, space_id, sha):
        return os.path.join(self.space_root(space_id), "assets", sha)

    def marks_doc_path(self, space_id):
        return os.path.join(self.space_root(space_id), "marks", "marks.json")

    def mark_file_path(self, space_id, sha):
        return os.path.join(self.space_root(space_id), "marks", "files", sha)

    def _store_room(self, space_id, delta):
        """Whether long-term storage takes `delta` more bytes for this space: None, or the refusal (reply args)."""
        if delta <= 0:
            return None
        if DISK_FLOOR and shutil.disk_usage(self.data_dir).free < DISK_FLOOR + delta:
            return 507, {"error": "官方服务器的存储快满了，暂停保存新的缩略图和项目；发稿不受影响。", "code": "disk_full"}
        if STORE_LIMIT and space_id != self.default_space and self.stored.get(space_id, 0) + delta > STORE_LIMIT:
            return 507, {"error": f"官方服务器上的存储已满 {STORE_LIMIT / 1e6:g} MB，关掉几个项目的共享能腾出地方。",
                         "code": "space_storage_full"}
        return None

    def _temp_room(self, n):
        """Temporary files (an original handed over, assets): only the last DISK_RESERVE of the disk is kept back."""
        if shutil.disk_usage(self.data_dir).free < n + DISK_RESERVE:
            return 507, {"error": "insufficient storage"}
        return None

    def _write_long_term_locked(self, handler, space_id, path, data):
        """Writes one long-term file in place of what was there, within the space's storage. True when written;
        otherwise the refusal has been sent. Hold self.lock."""
        old = os.path.getsize(path) if os.path.isfile(path) else 0
        refused = self._store_room(space_id, len(data) - old)
        if refused:
            handler.reply(*refused)
            return False
        os.makedirs(os.path.dirname(path), exist_ok=True)
        tmp = f"{path}.{secrets.token_hex(4)}.tmp"
        with open(tmp, "wb") as f:
            f.write(data)
        os.replace(tmp, path)
        self.stored[space_id] = max(0, self.stored.get(space_id, 0) + len(data) - old)
        return True

    def space_for_publisher_locked(self, pub_id):
        """The space this 发布机 is recorded in, or None: one in no space belongs to nobody's (never the owner's)."""
        row = self.registry.db.execute("SELECT space FROM publisher_spaces WHERE publisher=?", (pub_id,)).fetchone()
        return row["space"] if row else None

    def register_publisher_locked(self, pub_id, space_id):
        """Record a new 发布机 in a space, in the same transaction that made it. Hold self.lock."""
        self.registry.db.execute("INSERT OR REPLACE INTO publisher_spaces VALUES (?,?)", (pub_id, space_id))

    def space_state_locked(self, space_id):
        """(the account its traffic counts to, whether it is stopped) for a space. A space made by signing in counts
        to its Apple account, so deleting it and signing in again keeps the month's use. Hold self.lock."""
        row = self.registry.db.execute("""SELECT s.disabled, a.subject FROM spaces s
                                          LEFT JOIN space_accounts a ON a.space=s.id WHERE s.id=?""", (space_id,)).fetchone()
        if not row:
            return space_id, False
        return ("u_" + row["subject"][:16] if row["subject"] else space_id), row["disabled"] is not None

    def _forget_publishers_locked(self, pubs):
        """Remove these 发布机 and every key of theirs (paired phones, 交稿钥匙). Their folders are the caller's."""
        db = self.registry.db
        for p in pubs:
            db.execute("DELETE FROM delivery WHERE id IN (SELECT id FROM pairings WHERE publisher=?)", (p,))
            for table, col in (("pairings", "publisher"), ("devices", "publisher"), ("publisher_spaces", "publisher"),
                               ("publishers", "id")):
                db.execute(f"DELETE FROM {table} WHERE {col}=?", (p,))
            db.execute("UPDATE space_members SET publisher_id=NULL WHERE publisher_id=?", (p,))

    def _online_window_for_locked(self, member_id):
        hb = self.member_heartbeat_s.get(member_id)
        if hb is None:
            return ONLINE_WINDOW_S
        return min(ONLINE_WINDOW_S, max(5.0, hb * 2.0 + 5.0))

    def _member_online_locked(self, row, now_ts=None):
        if not row or row["revoked"]:
            return False
        t = now_ts if now_ts is not None else time.time()
        seen = row["last_seen"]
        window = self._online_window_for_locked(row["id"])
        if not seen or t - seen > window:
            return False
        off = row["offline_at"]
        if off is not None and off >= seen:
            return False
        return True

    def _member_dict_locked(self, row, now_ts=None):
        online = self._member_online_locked(row, now_ts)
        vols = []
        if row["volumes"]:
            try:
                v = json.loads(row["volumes"])
                if isinstance(v, list):
                    vols = v
            except ValueError:
                pass
        lan = None
        if row["lan_host"] and row["lan_port"] and row["lan_pin"]:
            lan = {"host": row["lan_host"], "port": row["lan_port"], "pin": row["lan_pin"]}
        return {
            "id": row["id"],
            "name": row["name"],
            "kind": row["kind"],
            "publisherId": row["publisher_id"],
            "sharesProjects": bool(row["shares_projects"]),
            "online": online,
            "lastSeen": row["last_seen"],
            "volumes": vols,
            **({"lan": lan} if lan else {}),
        }

    def auth_locked(self, header):
        """Authenticate a Space request. Hold self.lock.
        Returns (status, info) where info is dict(space, member, role, publisher, device) on success.
        """
        if not header or not header.startswith("Bearer "):
            return 401, {"error": "unauthorized"}
        raw = header[7:].strip()
        if not raw:
            return 401, {"error": "unauthorized"}
        hashed = _digest(raw)
        db = self.registry.db
        m = db.execute("SELECT * FROM space_members WHERE token_hash=?", (hashed,)).fetchone()
        if m:
            if m["revoked"]:
                return 401, {"error": "revoked"}
            if m["device_id"] and m["device_id"] != "legacy":
                d = db.execute("SELECT revoked FROM devices WHERE id=?", (m["device_id"],)).fetchone()
                if d and d["revoked"]:
                    return 401, {"error": "revoked"}
            account, stopped = self.space_state_locked(m["space"])
            if stopped:
                return 403, dict(self.DISABLED)
            return 200, {
                "space": m["space"],
                "account": account,
                "member": m["id"],
                "role": "member",
                "publisher": m["publisher_id"],
                "device": m["device_id"],
            }
        ident = self.registry.identity(header)
        if not ident:
            return 401, {"error": "unauthorized"}
        role, pub, dev = ident
        if role == "revoked":
            return 401, {"error": "revoked"}
        space_id = self.space_for_publisher_locked(pub)
        if space_id is None:
            return 403, {"error": "no_space"}
        account, stopped = self.space_state_locked(space_id)
        if stopped:
            return 403, dict(self.DISABLED)
        linked = None
        if role == "worker":
            linked = db.execute(
                "SELECT id FROM space_members WHERE space=? AND publisher_id=? AND device_id IS NULL AND revoked=0 ORDER BY created LIMIT 1",
                (space_id, pub),
            ).fetchone()
        elif dev:
            linked = db.execute(
                "SELECT id FROM space_members WHERE space=? AND device_id=? AND revoked=0 ORDER BY created LIMIT 1",
                (space_id, dev),
            ).fetchone()
        return 200, {
            "space": space_id,
            "account": account,
            "member": linked["id"] if linked else None,
            "role": role,
            "publisher": pub,
            "device": dev,
        }

    def _expire_invites_locked(self, restart=False):
        db = self.registry.db
        t = time.time()
        rows = db.execute(
            "SELECT id, member_id FROM space_invites WHERE state='approved' AND (expires<=? OR ?)",
            (t, 1 if restart else 0),
        ).fetchall()
        for r in rows:
            db.execute("DELETE FROM space_invite_delivery WHERE id=?", (r["id"],))
            if r["member_id"]:
                db.execute("UPDATE space_members SET revoked=1 WHERE id=? AND last_seen IS NULL", (r["member_id"],))
            db.execute("UPDATE space_invites SET state='expired' WHERE id=?", (r["id"],))
        db.execute("UPDATE space_invites SET state='expired' WHERE state IN ('waiting','pending') AND expires<=?", (t,))

    def _enqueue_pull_locked(self, space_id, origin_id, requester_id, kind, payload, ttl=50.0):
        req_id = _new_id("rq_")
        now_ts = time.time()
        req = {
            "id": req_id,
            "space": space_id,
            "origin": origin_id,
            "requester": requester_id,
            "kind": kind,
            "payload": payload,
            "created": now_ts,
            "deadline": now_ts + ttl,
            "state": "queued",
            "reply": None,
        }
        self.pull_queues.setdefault(origin_id, []).append(req)
        self.pull_by_id[req_id] = req
        self._wake_member_locked(origin_id)
        return req

    def _wake_member_locked(self, member_id):
        """Wake the pull/waits of this one device. Hold self.lock."""
        w = self.pull_waits.get(member_id)
        if w:
            w["cond"].notify_all()

    def _prune_pulls_locked(self, origin_id=None):
        t = time.time()
        origins = [origin_id] if origin_id else list(self.pull_queues.keys())
        for oid in origins:
            q = self.pull_queues.get(oid)
            if not q:
                continue
            keep = []
            for r in q:
                if r["state"] in ("done", "failed") and t - r["created"] > 120:
                    self.pull_by_id.pop(r["id"], None)
                elif r["state"] in ("queued", "taken") and t > r["deadline"] + 10:
                    r["state"] = "failed"
                    r["reply"] = {"ok": False, "code": 504, "error": "origin_timeout"}
                    self.pull_by_id.pop(r["id"], None)
                else:
                    keep.append(r)
            if keep:
                self.pull_queues[oid] = keep
            else:
                self.pull_queues.pop(oid, None)

    def _delete_transfer_files(self, space_id, tid):
        tdir = self.transfer_dir(space_id, tid)
        shutil.rmtree(tdir, ignore_errors=True)

    def cleanup(self):
        """Called periodically from relay.py's janitor()."""
        t = time.time()
        with self.lock, self.registry.db:
            self._expire_invites_locked()
            self._prune_pulls_locked()
            for d, ttl in ((self.apple_waits, 600), (self.apple_tickets, 60)):
                for k in [k for k, v in d.items() if t - v["at"] > ttl]:
                    del d[k]
            for k in [k for k, at in self.apple_nonces.items() if t - at > 900]:
                del self.apple_nonces[k]
            self.registry.db.execute("DELETE FROM signups WHERE day<?", (time.strftime("%Y-%m-%d", time.gmtime(t - 2 * 86400)),))
            known = {r["id"] for r in self.registry.db.execute("SELECT id FROM spaces")}
            expired_tids = [
                tid for tid, tr in self.transfers.items()
                if t - tr["created"] > TRANSFER_TTL_S or (tr["state"] in ("deleted", "failed") and t - tr["updated"] > 120)
            ]
            for tid in expired_tids:
                tr = self.transfers.pop(tid, None)
                if tr:
                    self._delete_transfer_files(tr["space"], tid)
        spaces_dir = os.path.join(self.data_dir, "spaces")
        if not os.path.isdir(spaces_dir):
            return
        try:
            for sp in os.scandir(spaces_dir):
                if not sp.is_dir():
                    continue
                if sp.name not in known:  # a write that raced DELETE space
                    shutil.rmtree(sp.path, ignore_errors=True)
                    continue
                troot = os.path.join(sp.path, "transfers")
                if os.path.isdir(troot):
                    for entry in os.scandir(troot):
                        try:
                            if t - entry.stat().st_mtime > TRANSFER_TTL_S:
                                shutil.rmtree(entry.path, ignore_errors=True)
                        except OSError:
                            pass
                aroot = os.path.join(sp.path, "assets")
                if os.path.isdir(aroot):
                    for entry in os.scandir(aroot):
                        try:
                            if t - entry.stat().st_mtime > ASSET_TTL_S:
                                os.remove(entry.path)
                        except OSError:
                            pass
                croot = os.path.join(sp.path, "commands")
                if os.path.isdir(croot):
                    for entry in os.scandir(croot):
                        try:
                            if t - entry.stat().st_mtime > 7 * 86400:
                                os.remove(entry.path)
                        except OSError:
                            pass
                # 水印 pictures the space's list no longer names (replaced, deleted, or sent and never listed).
                froot = os.path.join(sp.path, "marks", "files")
                if os.path.isdir(froot):
                    doc = _read_json(os.path.join(sp.path, "marks", "marks.json"), {}) or {}
                    used = set((doc.get("files") or {}).values())
                    for k in (doc.get("kits") or {}).values():
                        used.update((k.get("files") or {}).values() if isinstance(k, dict) else ())
                    for entry in os.scandir(froot):
                        try:
                            if entry.name not in used and t - entry.stat().st_mtime > 3600:
                                os.remove(entry.path)
                        except OSError:
                            pass
        except OSError:
            pass
        measured = self._measure()
        with self.lock:
            self.stored = measured

    def _measure(self):
        """Each space's long-term storage on disk now (a write since adds itself, cleanup() measures again)."""
        spaces_dir = os.path.join(self.data_dir, "spaces")
        if not os.path.isdir(spaces_dir):
            return {}
        return {sp.name: sum(_tree_bytes(os.path.join(sp.path, d)) for d in LONG_TERM)
                for sp in os.scandir(spaces_dir) if sp.is_dir()}

    # ---------------- HTTP Dispatch ----------------

    def handle(self, handler, relay_mod):
        """Handle /api/space/* on relay.py's Handler. Returns True (handled)."""
        method = handler.command
        parsed = urllib.parse.urlsplit(handler.path)
        raw_path = parsed.path.rstrip("/")
        query = urllib.parse.parse_qs(parsed.query, keep_blank_values=False)
        if not raw_path.startswith("/api/space"):
            handler.reply(404, {"error": "not found"})
            return True
        sub = raw_path[len("/api/space"):].lstrip("/")
        parts = [urllib.parse.unquote(x) for x in sub.split("/")] if sub else []

        # Public invite claim & result (unauthenticated, rate-limited)
        if method == "POST" and parts == ["invites", "claim"]:
            return self._invite_claim(handler)
        if method == "POST" and len(parts) == 3 and parts[0] == "invites" and parts[2] == "result":
            return self._invite_result(handler, parts[1])
        if parts[:2] == ["auth", "apple"]:
            return self._apple(handler, relay_mod, method, parts[2:], query)

        # Authenticated routes
        with self.lock, self.registry.db:
            code, auth = self.auth_locked(handler.headers.get("Authorization", ""))
        if code != 200:
            handler.close_connection = True
            handler.reply(code, auth)
            return True
        # What the space moves counts to its month on the official relay (relay.py ACCOUNT_MONTH).
        handler.account = auth["account"]
        way = _moves(method, parts) or ("up" if handler.big_body() else None)
        if way and handler.over(way):
            return True

        # Cross-publisher job relay within the same Space:
        # /api/space/relay/<targetPub>/jobs/...
        if len(parts) >= 3 and parts[0] == "relay" and parts[2] == "jobs":
            return self._space_relay_job(handler, relay_mod, auth, parts[1], parts[2:])

        if method == "POST" and parts == ["enroll"]:
            return self._enroll(handler, auth)
        if method == "POST" and parts == ["invites"]:
            return self._invite_issue(handler, auth)
        if len(parts) == 2 and parts[0] == "invites" and method == "GET":
            return self._invite_status(handler, auth, parts[1])
        if len(parts) == 3 and parts[0] == "invites" and parts[2] in ("approve", "deny") and method == "POST":
            return self._invite_decide(handler, auth, parts[1], parts[2])
        if method == "DELETE" and len(parts) == 2 and parts[0] == "members":
            return self._revoke_member(handler, auth, parts[1])
        if method == "POST" and parts == ["publishers"]:
            return self._open_publisher(handler, auth, relay_mod)
        if method == "DELETE" and len(parts) == 2 and parts[0] == "publishers":
            return self._remove_publisher(handler, auth, parts[1])
        if method == "POST" and len(parts) == 3 and parts[0] == "publishers" and parts[2] == "device":
            return self._publisher_key(handler, auth, parts[1])
        if method == "GET" and parts == ["usage"]:
            handler.reply(200, self._quota(auth, relay_mod))
            return True
        if method == "DELETE" and parts == []:
            return self._delete_space(handler, auth)

        if method == "POST" and parts == ["heartbeat"]:
            return self._heartbeat(handler, auth)
        if method == "POST" and parts == ["offline"]:
            return self._offline(handler, auth)
        if method == "GET" and parts == ["devices"]:
            return self._list_devices(handler, auth, relay_mod)

        if parts == ["projects"] and method == "GET":
            return self._list_projects(handler, auth, query)
        if len(parts) == 2 and parts[0] == "projects":
            pid = parts[1]
            if not PROJECT_ID_RE.fullmatch(pid):
                handler.reply(400, {"error": "bad project id"})
                return True
            if method == "PUT":
                return self._put_project(handler, auth, pid)
            if method == "GET":
                return self._get_project(handler, auth, pid)
            if method == "DELETE":
                return self._delete_project(handler, auth, pid)

        if len(parts) == 4 and parts[0] == "projects" and parts[2] == "thumbs":
            pid, bidx = parts[1], parts[3]
            if not PROJECT_ID_RE.fullmatch(pid) or not re.fullmatch(r"[0-9]{1,4}", bidx):
                handler.reply(400, {"error": "bad bundle"})
                return True
            if method == "PUT":
                return self._put_thumb_bundle(handler, auth, pid, int(bidx))
            if method == "GET":
                return self._get_thumb_bundle(handler, auth, pid, int(bidx))

        if len(parts) >= 4 and parts[0] == "projects" and parts[2] == "thumb" and method == "GET":
            pid = parts[1]
            item_id = query.get("itemId", ["/".join(parts[3:])])[0]
            if not PROJECT_ID_RE.fullmatch(pid) or not _valid_item_id(item_id):
                handler.reply(400, {"error": "bad item"})
                return True
            return self._get_single_thumb(handler, auth, pid, item_id)

        if len(parts) == 3 and parts[0] == "projects" and parts[2] == "mutate" and method == "POST":
            pid = parts[1]
            if not PROJECT_ID_RE.fullmatch(pid):
                handler.reply(400, {"error": "bad project id"})
                return True
            return self._mutate_project(handler, auth, pid)

        if parts == ["pull", "wait"] and method == "POST":
            return self._pull_wait(handler, auth, query)
        if len(parts) == 3 and parts[0] == "pull" and parts[2] == "reply" and method == "POST":
            return self._pull_reply(handler, auth, parts[1])

        if len(parts) >= 4 and parts[0] == "media" and method == "GET":
            item_id = query.get("itemId", ["/".join(parts[3:])])[0]
            return self._get_media_rendezvous(handler, auth, parts[1], parts[2], item_id, query)
        if parts == ["media", "request"] and method == "POST":
            return self._request_media(handler, auth)

        if len(parts) >= 2 and parts[0] == "transfers":
            return self._handle_transfer(handler, auth, parts[1:], query)

        if parts == ["marks"] and method == "GET":
            return self._get_marks(handler, auth, query)
        if parts == ["marks"] and method == "POST":
            return self._merge_marks(handler, auth)
        if len(parts) == 2 and parts[0] == "markfiles":
            return self._handle_mark_file(handler, auth, parts[1])

        if len(parts) == 2 and parts[0] == "assets":
            return self._handle_asset(handler, auth, parts[1])

        if parts == ["commands"] and method == "POST":
            return self._create_command(handler, auth)
        if len(parts) == 2 and parts[0] == "commands":
            if method == "GET":
                return self._get_command(handler, auth, parts[1])
            if method == "DELETE":
                return self._cancel_command(handler, auth, parts[1])
        if len(parts) == 3 and parts[0] == "commands" and parts[2] == "report" and method == "POST":
            return self._report_command(handler, auth, parts[1])

        handler.reply(404, {"error": "not found"})
        return True

    # ---------------- Enroll & Invites ----------------

    def _enroll(self, handler, auth):
        b = handler.json_body() if handler.headers.get("Content-Length", "0") != "0" else {}
        if b is None:
            handler.reply(400, {"error": "bad request"})
            return True
        name = _label(b.get("name"), "设备", 64)
        kind = b.get("kind") if b.get("kind") in ("macmini", "macbook", "imac", "mac", "ipad", "iphone") else "mac"
        shares = 1 if b.get("sharesProjects", True) else 0
        dev_key = _label(b.get("deviceKey"), "", 80) or None
        pub_id = b.get("publisherId") if isinstance(b.get("publisherId"), str) and SPACE_ID_RE.fullmatch(b["publisherId"]) else None
        space_id = auth["space"]
        now_ts = time.time()

        with self.lock, self.registry.db:
            db = self.registry.db
            # Validate requested publisherId actually belongs to this space if given.
            if pub_id:
                prow = db.execute("SELECT id FROM publishers WHERE id=?", (pub_id,)).fetchone()
                if not prow or self.space_for_publisher_locked(pub_id) != space_id:
                    pub_id = None
            if not pub_id and auth["role"] == "worker":
                pub_id = auth["publisher"]

            existing = None
            if auth["role"] == "member" and auth["member"]:
                existing = db.execute("SELECT * FROM space_members WHERE id=? AND space=? AND revoked=0",
                                      (auth["member"], space_id)).fetchone()
            elif dev_key:
                # Match by device_key first so two distinct devices bootstrapping with a shared legacy
                # worker/device token become distinct space members instead of rotating each other's token.
                existing = db.execute("SELECT * FROM space_members WHERE space=? AND device_key=? AND revoked=0",
                                      (space_id, dev_key)).fetchone()
            elif auth["member"]:
                existing = db.execute("SELECT * FROM space_members WHERE id=? AND space=? AND revoked=0",
                                      (auth["member"], space_id)).fetchone()

            token_out = None
            if existing:
                mid = existing["id"]
                if auth["role"] != "member" or b.get("rotate") is True or not existing["token_hash"]:
                    token_out = "pfs_" + secrets.token_urlsafe(32)
                    db.execute(
                        """UPDATE space_members SET name=?, kind=?, token_hash=?, publisher_id=COALESCE(?, publisher_id),
                           device_id=COALESCE(?, device_id), device_key=COALESCE(?, device_key), shares_projects=?, last_seen=?, offline_at=NULL
                           WHERE id=?""",
                        (name, kind, _digest(token_out), pub_id, auth["device"], dev_key, shares, now_ts, mid),
                    )
                else:
                    db.execute(
                        """UPDATE space_members SET name=?, kind=?, publisher_id=COALESCE(?, publisher_id),
                           shares_projects=?, last_seen=?, offline_at=NULL WHERE id=?""",
                        (name, kind, pub_id, shares, now_ts, mid),
                    )
                row = db.execute("SELECT * FROM space_members WHERE id=?", (mid,)).fetchone()
            else:
                mid = _new_id("m_")
                token_out = "pfs_" + secrets.token_urlsafe(32)
                db.execute(
                    """INSERT INTO space_members(id,space,name,kind,token_hash,publisher_id,device_id,device_key,
                       shares_projects,last_seen,created,revoked) VALUES (?,?,?,?,?,?,?,?,?,?,?,0)""",
                    (mid, space_id, name, kind, _digest(token_out), pub_id, auth["device"], dev_key, shares, now_ts, now_ts),
                )
                row = db.execute("SELECT * FROM space_members WHERE id=?", (mid,)).fetchone()
            sp = db.execute("SELECT id,name FROM spaces WHERE id=?", (space_id,)).fetchone()
            member_dict = self._member_dict_locked(row, now_ts)
            lan_key = self._ensure_space_lan_key_locked(space_id)

        os.makedirs(self.space_root(space_id), exist_ok=True)
        out = {"space": dict(sp), "member": member_dict, "lanKey": lan_key}
        if token_out:
            out["token"] = token_out
        handler.reply(200, out)
        return True

    def _invite_issue(self, handler, auth):
        alphabet = "23456789ABCDEFGHJKMNPQRSTUVWXYZ"
        space_id = auth["space"]
        t = time.time()
        with self.lock, self.registry.db:
            self._expire_invites_locked()
            db = self.registry.db
            db.execute("UPDATE space_invites SET state='expired' WHERE space=? AND state IN ('waiting','pending')", (space_id,))
            iid = _new_id("si_")
            while True:
                code = "".join(secrets.choice(alphabet) for _ in range(8))
                h = _digest(code)
                if not db.execute("SELECT id FROM space_invites WHERE code_hash=?", (h,)).fetchone():
                    break
            db.execute(
                "INSERT INTO space_invites(id,space,code_hash,created,expires,state) VALUES (?,?,?,?,?,'waiting')",
                (iid, space_id, h, t, t + 600),
            )
        handler.reply(200, {"id": iid, "code": code, "expires": t + 600})
        return True

    def _invite_claim(self, handler):
        ip = handler.source_ip()
        with self.lock:
            if self.registry.limited("claim", ip, self.registry.claims_per_minute):
                handler.close_connection = True
                handler.reply(429, {"error": "rate limited"})
                return True
        b = handler.json_body(4096)
        if b is None:
            handler.reply(400, {"error": "bad request"})
            return True
        code = b.get("code")
        key = code.replace("-", "").replace(" ", "").upper() if isinstance(code, str) else ""
        dev = b.get("device") if isinstance(b.get("device"), dict) else {}
        dname = _label(dev.get("name"), "新设备", 64)
        dkind = dev.get("kind") if dev.get("kind") in ("macmini", "macbook", "imac", "mac", "ipad", "iphone") else "iphone"
        with self.lock, self.registry.db:
            if self.registry.missed_too_often(ip):
                handler.reply(429, {"error": "rate limited"})
                return True
            self._expire_invites_locked()
            db = self.registry.db
            r = db.execute("SELECT * FROM space_invites WHERE code_hash=? AND state='waiting'", (_digest(key),)).fetchone()
            if not r:
                self.registry.missed(ip)
                handler.reply(404, {"error": "bad code"})
                return True
            check = "%04d" % secrets.randbelow(10000)
            poll = secrets.token_urlsafe(32)
            db.execute(
                "UPDATE space_invites SET state='pending',device_name=?,device_kind=?,check_code=?,poll_hash=? WHERE id=?",
                (dname, dkind, check, _digest(poll), r["id"]),
            )
            sp = db.execute("SELECT id,name FROM spaces WHERE id=?", (r["space"],)).fetchone()
            out = {"id": r["id"], "check": check, "poll": poll, "expires": r["expires"], "space": dict(sp)}
        handler.reply(200, out)
        return True

    def _invite_status(self, handler, auth, iid):
        with self.lock, self.registry.db:
            self._expire_invites_locked()
            r = self.registry.db.execute(
                "SELECT * FROM space_invites WHERE id=? AND space=?", (iid, auth["space"])
            ).fetchone()
            if not r:
                handler.reply(404, {"error": "not found"})
                return True
            dev = {"name": r["device_name"], "kind": r["device_kind"]} if r["poll_hash"] else None
            out = {"state": r["state"], "expires": r["expires"], "device": dev, "check": r["check_code"]}
        handler.reply(200, out)
        return True

    def _invite_decide(self, handler, auth, iid, action):
        with self.lock, self.registry.db:
            self._expire_invites_locked()
            db = self.registry.db
            r = db.execute("SELECT * FROM space_invites WHERE id=? AND space=?", (iid, auth["space"])).fetchone()
            if not r:
                handler.reply(404, {"error": "not found"})
                return True
            if r["state"] != "pending":
                handler.reply(409, {"error": "not pending"})
                return True
            if action == "deny":
                db.execute("UPDATE space_invites SET state='denied' WHERE id=?", (iid,))
                handler.reply(200, {"ok": True})
                return True
            t = time.time()
            mid = _new_id("m_")
            token = "pfs_" + secrets.token_urlsafe(32)
            db.execute(
                """INSERT INTO space_members(id,space,name,kind,token_hash,shares_projects,created,revoked)
                   VALUES (?,?,?,?,?,1,?,0)""",
                (mid, auth["space"], r["device_name"] or "设备", r["device_kind"] or "iphone", _digest(token), t),
            )
            db.execute(
                "UPDATE space_invites SET state='approved',member_id=?,expires=? WHERE id=?",
                (mid, t + 600, iid),
            )
            db.execute("INSERT OR REPLACE INTO space_invite_delivery VALUES (?,?)", (iid, token))
            out = {"ok": True, "member": {"id": mid, "name": r["device_name"] or "设备", "kind": r["device_kind"] or "iphone"}}
        handler.reply(200, out)
        return True

    def _invite_result(self, handler, iid):
        ip = handler.source_ip()
        with self.lock:
            if self.registry.limited("result", ip, 120):
                handler.close_connection = True
                handler.reply(429, {"error": "rate limited"})
                return True
        b = handler.json_body(4096)
        if b is None:
            handler.reply(400, {"error": "bad request"})
            return True
        poll = b.get("poll")
        with self.lock, self.registry.db:
            self._expire_invites_locked()
            db = self.registry.db
            r = db.execute("SELECT * FROM space_invites WHERE id=?", (iid,)).fetchone()
            if not r or not isinstance(poll, str) or not hmac.compare_digest(_digest(poll), r["poll_hash"] or ""):
                handler.reply(404, {"error": "not found"})
                return True
            res = {"state": r["state"]}
            if r["state"] == "approved":
                deliv = db.execute("SELECT token FROM space_invite_delivery WHERE id=?", (iid,)).fetchone()
                if not deliv:
                    handler.reply(410, {"error": "expired"})
                    return True
                sp = db.execute("SELECT id,name FROM spaces WHERE id=?", (r["space"],)).fetchone()
                m = db.execute("SELECT * FROM space_members WHERE id=?", (r["member_id"],)).fetchone()
                res.update(token=deliv["token"], space=dict(sp), member=self._member_dict_locked(m))
                db.execute("DELETE FROM space_invite_delivery WHERE id=?", (iid,))
                db.execute("UPDATE space_invites SET state='done' WHERE id=?", (iid,))
        handler.reply(200, res)
        return True

    def _revoke_member(self, handler, auth, mid):
        with self.lock, self.registry.db:
            db = self.registry.db
            n = db.execute(
                "UPDATE space_members SET revoked=1, offline_at=? WHERE id=? AND space=? AND revoked=0",
                (time.time(), mid, auth["space"]),
            ).rowcount
            if not n:
                handler.reply(404, {"error": "not found"})
                return True
            db.execute("DELETE FROM devices WHERE space_member=?", (mid,))
            self._wake_member_locked(mid)
        handler.reply(200, {"ok": True})
        return True

    # ---------------- Signing in with Apple, the space's 发布机, its month, deleting it ----------------

    def _apple(self, handler, relay_mod, method, rest, query):
        """POST auth/apple: the App on iPhone and iPad hands in the token Apple's own sign-in gave it.
        GET auth/apple/start → Apple → POST auth/apple/callback → oneflow://auth?ticket=… → POST auth/apple/exchange:
        the Mac (no Apple sign-in for an App from the website) signs in in a browser window; only the App that
        started it holds the verifier that turns the ticket into a key."""
        if not (APPLE_AUDIENCES or APPLE_SERVICES_ID):
            handler.reply(404, {"error": "not found"})
            return True
        ip = handler.source_ip()
        with self.lock:
            limited = self.registry.limited("signin", ip, self.registry.claims_per_minute * 4)
        if limited:
            handler.close_connection = True
            handler.reply(429, {"error": "rate limited"})
            return True
        t = time.time()
        failed = {"error": "Apple 登录没通过，再试一次。", "code": "apple_failed"}
        if method == "POST" and rest == []:
            b = handler.json_body(16384) or {}
            nonce = b.get("nonce")
            if not isinstance(nonce, str) or not 16 <= len(nonce) <= 128:
                handler.reply(400, {"error": "bad request"})
                return True
            with self.lock:
                used = nonce in self.apple_nonces
                self.apple_nonces[nonce] = t
            sub = not used and apple_subject(b.get("idToken"), APPLE_AUDIENCES, hashlib.sha256(nonce.encode()).hexdigest())
            if not sub:
                handler.reply(401, failed)
                return True
            return self._sign_in(handler, sub, b, ip)
        if method == "GET" and rest == ["start"]:
            challenge = query.get("challenge", [""])[0]
            if not APPLE_SERVICES_ID or not re.fullmatch(r"[A-Za-z0-9_-]{43,128}", challenge):
                handler.reply(400, {"error": "bad request"})
                return True
            state, nonce = secrets.token_urlsafe(24), secrets.token_urlsafe(24)
            with self.lock:
                full = len(self.apple_waits) >= 10000
                if not full:
                    self.apple_waits[state] = {"challenge": challenge, "nonce": nonce, "at": t}
            if full:
                handler.reply(503, {"error": "busy"})
                return True
            # No scope: Apple gives no name and no email, only the account's stable id.
            return self._redirect(handler, APPLE_AUTHORIZE_URL + "?" + urllib.parse.urlencode({
                "client_id": APPLE_SERVICES_ID, "redirect_uri": relay_mod.PUBLIC.rstrip("/") + "/api/space/auth/apple/callback",
                "response_type": "code id_token", "response_mode": "form_post", "state": state, "nonce": nonce}))
        if method == "POST" and rest == ["callback"]:
            raw = handler.body(16384)
            form = urllib.parse.parse_qs(raw.decode("utf-8", "replace")) if raw else {}
            field = lambda k: (form.get(k) or [""])[0]
            with self.lock:
                wait = self.apple_waits.pop(field("state"), None)
            sub = wait and t - wait["at"] < 600 and apple_subject(field("id_token"), {APPLE_SERVICES_ID}, wait["nonce"])
            if not sub:
                return self._redirect(handler, f"{APP_SCHEME}://auth?error={'cancelled' if field('error') else 'failed'}")
            ticket = secrets.token_urlsafe(32)
            with self.lock:
                self.apple_tickets[ticket] = {"sub": sub, "challenge": wait["challenge"], "at": t}
            return self._redirect(handler, f"{APP_SCHEME}://auth?ticket={ticket}")
        if method == "POST" and rest == ["exchange"]:
            b = handler.json_body(16384) or {}
            ticket, verifier = b.get("ticket"), b.get("verifier")
            with self.lock:
                tk = self.apple_tickets.pop(ticket, None) if isinstance(ticket, str) else None
            if not (tk and t - tk["at"] < 60 and isinstance(verifier, str) and hmac.compare_digest(
                    base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).rstrip(b"=").decode(), tk["challenge"])):
                handler.reply(401, failed)
                return True
            return self._sign_in(handler, tk["sub"], b, ip)
        handler.reply(404, {"error": "not found"})
        return True

    def _redirect(self, handler, url):
        handler.send_response(302)
        handler.send_header("Location", url)
        handler.send_header("Content-Length", "0")
        handler.send_header("Cache-Control", "no-store")
        handler.end_headers()
        return True

    def _sign_in(self, handler, sub, b, ip):
        """This device joins the space of this Apple account (made now if it has none), as a member of its own."""
        dev = b.get("device") if isinstance(b.get("device"), dict) else {}
        name = _label(dev.get("name"), "设备", 64)
        kind = dev.get("kind") if dev.get("kind") in KINDS else "iphone"
        dev_key = _label(b.get("deviceKey"), "", 80) or None
        subject = hmac.new(self.salt, sub.encode(), hashlib.sha256).hexdigest()
        t = time.time()
        g = time.gmtime(t)
        day = time.strftime("%Y-%m-%d", g)
        tomorrow = calendar.timegm((g.tm_year, g.tm_mon, g.tm_mday, 0, 0, 0)) + 86400
        source = hmac.new(self.salt, ip.encode(), hashlib.sha256).hexdigest()[:16]
        with self.lock, self.registry.db:
            db = self.registry.db
            row = db.execute("SELECT space FROM space_accounts WHERE provider='apple' AND subject=?", (subject,)).fetchone()
            refused, created = None, not row
            if row:
                space_id = row["space"]
                if self.space_state_locked(space_id)[1]:
                    refused = 403, dict(self.DISABLED)
            elif not SIGNUPS:
                refused = 403, {"error": "官方服务器还没开放注册。", "code": "signup_closed"}
            elif db.execute("SELECT COUNT(*) FROM space_accounts").fetchone()[0] >= SPACES_MAX:
                refused = 503, {"error": "官方服务器的名额暂时满了，过几天再试；也可以先用同一 Wi-Fi 或 iCloud 同步。",
                                "code": "signup_full"}
            elif db.execute("SELECT COALESCE(SUM(n), 0) FROM signups WHERE day=?", (day,)).fetchone()[0] >= SIGNUPS_PER_DAY:
                refused = 429, {"error": "今天来开户的人太多了，明天再试。", "code": "signup_day_limit", "resetAt": tomorrow}
            elif (db.execute("SELECT n FROM signups WHERE day=? AND source=?", (day, source)).fetchone() or [0])[0] >= SIGNUPS_PER_SOURCE_DAY:
                refused = 429, {"error": "这个网络今天新开的空间太多了，明天再试。", "code": "signup_source_limit", "resetAt": tomorrow}
            else:
                space_id = _new_id("s_")
                db.execute("INSERT INTO spaces(id,name,created,lan_key) VALUES (?,?,?,?)",
                           (space_id, "我的设备", t, secrets.token_hex(32)))
                db.execute("INSERT INTO space_accounts VALUES ('apple',?,?,?)", (subject, space_id, t))
                db.execute("""INSERT INTO signups VALUES (?,?,1)
                              ON CONFLICT(day, source) DO UPDATE SET n=n+1""", (day, source))
            if not refused:
                token = "pfs_" + secrets.token_urlsafe(32)
                m = dev_key and db.execute("SELECT id FROM space_members WHERE space=? AND device_key=? AND revoked=0",
                                           (space_id, dev_key)).fetchone()
                if m:  # the same device again (the App put back): its old key stops here
                    mid = m["id"]
                    db.execute("UPDATE space_members SET name=?, kind=?, token_hash=?, last_seen=?, offline_at=NULL WHERE id=?",
                               (name, kind, _digest(token), t, mid))
                elif db.execute("SELECT COUNT(*) FROM space_members WHERE space=? AND revoked=0",
                                (space_id,)).fetchone()[0] >= MEMBERS_PER_SPACE:
                    refused = 409, {"error": f"这个空间里的设备已满 {MEMBERS_PER_SPACE} 台，先在别的设备上移除几台。",
                                    "code": "space_members_full"}
                else:
                    mid = _new_id("m_")
                    db.execute("""INSERT INTO space_members(id,space,name,kind,token_hash,device_key,shares_projects,
                                  last_seen,created,revoked) VALUES (?,?,?,?,?,?,1,?,?,0)""",
                               (mid, space_id, name, kind, _digest(token), dev_key, t, t))
            if not refused:
                sp = db.execute("SELECT id,name,lan_key FROM spaces WHERE id=?", (space_id,)).fetchone()
                member = self._member_dict_locked(db.execute("SELECT * FROM space_members WHERE id=?", (mid,)).fetchone(), t)
        if refused:
            handler.reply(*refused)
            return True
        os.makedirs(self.space_root(space_id), exist_ok=True)
        handler.reply(200, {"space": {"id": sp["id"], "name": sp["name"]}, "member": member, "token": token,
                            "lanKey": sp["lan_key"], "created": created})
        return True

    def _open_publisher(self, handler, auth, relay_mod):
        """This device becomes a 发布机 of its space (POST publishers). Asked again, the same 发布机 gets a new key."""
        if auth["role"] != "member":
            handler.reply(403, {"error": "forbidden"})
            return True
        b = handler.json_body(4096) if handler.headers.get("Content-Length", "0") != "0" else {}
        if b is None:
            handler.reply(400, {"error": "bad request"})
            return True
        name = _label(b.get("name"), "发布机", 40)
        token = "pfw_" + secrets.token_urlsafe(32)
        reg, space_id = self.registry, auth["space"]
        with self.lock, reg.db:
            db = reg.db
            pub = db.execute("SELECT publisher_id FROM space_members WHERE id=?", (auth["member"],)).fetchone()[0]
            refused = None
            if (pub and pub != reg.owner and self.space_for_publisher_locked(pub) == space_id
                    and db.execute("SELECT 1 FROM publishers WHERE id=?", (pub,)).fetchone()):
                db.execute("UPDATE publishers SET name=?, worker_hash=? WHERE id=?", (name, _digest(token), pub))
            elif db.execute("SELECT COUNT(*) FROM publisher_spaces WHERE space=?", (space_id,)).fetchone()[0] >= PUBLISHERS_PER_SPACE:
                refused = 409, {"error": f"这个空间的发布机已满 {PUBLISHERS_PER_SPACE} 台，先在别的设备上移除一台。",
                                "code": "space_publishers_full"}
            else:
                pub = reg.publisher_new(name, _digest(token))["id"]
                self.register_publisher_locked(pub, space_id)
                db.execute("UPDATE space_members SET publisher_id=? WHERE id=?", (pub, auth["member"]))
        if refused:
            handler.reply(*refused)
            return True
        relay_mod.prepare_root(reg.root(pub))
        handler.reply(200, {"publisher": {"id": pub, "name": name}, "token": token})
        return True

    def _remove_publisher(self, handler, auth, pub):
        """A 发布机 of this space stops being one: its key, the phones paired with it and the 交稿钥匙 for it stop
        working; the posts it had not sent go with its folder."""
        reg = self.registry
        with self.lock, reg.db:
            mine = pub != reg.owner and self.space_for_publisher_locked(pub) == auth["space"]
            if mine:
                self._forget_publishers_locked([pub])
        if not mine:
            handler.reply(404, {"error": "not found"})
            return True
        shutil.rmtree(reg.root(pub), ignore_errors=True)
        handler.reply(200, {"ok": True})
        return True

    def _publisher_key(self, handler, auth, pub):
        """A 交稿钥匙 for a 发布机 of this space, for this member (no pairing: they are the same person's devices).
        Asked again, the old one stops working."""
        if auth["role"] != "member":
            handler.reply(403, {"error": "forbidden"})
            return True
        reg = self.registry
        with self.lock, reg.db:
            db = reg.db
            found = (self.space_for_publisher_locked(pub) == auth["space"]
                     and db.execute("SELECT 1 FROM publishers WHERE id=?", (pub,)).fetchone())
            if found:
                mid = auth["member"]
                name = db.execute("SELECT name FROM space_members WHERE id=?", (mid,)).fetchone()[0]
                db.execute("DELETE FROM devices WHERE publisher=? AND space_member=?", (pub, mid))
                d = reg.device_new(pub, "space", name, "")
                db.execute("UPDATE devices SET space_member=? WHERE id=?", (mid, d["device"]["id"]))
                out = dict(d, publisher=reg.publisher(pub))
        if not found:
            handler.reply(404, {"error": "not found"})
            return True
        handler.reply(200, out)
        return True

    def _quota(self, auth, relay_mod):
        """This month's use against the line, and the long-term storage (GET usage; also in GET devices)."""
        used, limit = relay_mod.USAGE.of(auth["account"]), relay_mod.ACCOUNT_MONTH or None
        g = time.gmtime()
        m = relay_mod.read_json(relay_mod.TRAFFIC_FILE, {}) or {} if relay_mod.TRAFFIC_FILE else {}
        machine = (m.get("month") == relay_mod.this_month() and bool(m.get("allowance"))
                   and m.get("used", 0) >= relay_mod.MACHINE_UPLOADS * m["allowance"])
        own = auth["space"] == self.default_space
        return {"month": relay_mod.this_month(), "used": used, "limit": limit,
                "resets": calendar.timegm((g.tm_year + g.tm_mon // 12, g.tm_mon % 12 + 1, 1, 0, 0, 0)),
                "stored": self.stored.get(auth["space"], 0), "storeLimit": None if own else (STORE_LIMIT or None),
                "paused": bool(limit and used >= limit) or machine}

    def _delete_space(self, handler, auth):
        """Everything of this space goes: its devices' keys, invitations, projects, 发布机 (and their posts), files.
        What it moved this month stays counted to its Apple account."""
        if auth["role"] != "member":
            handler.reply(403, {"error": "forbidden"})
            return True
        space_id, reg = auth["space"], self.registry
        if space_id == self.default_space:
            handler.reply(403, {"error": "这台服务器主人的空间不能这样删。"})
            return True
        with self.lock, reg.db:
            db = reg.db
            pubs = [r[0] for r in db.execute("SELECT publisher FROM publisher_spaces WHERE space=?", (space_id,))
                    if r[0] != reg.owner]
            self._forget_publishers_locked(pubs)
            mids = [r[0] for r in db.execute("SELECT id FROM space_members WHERE space=?", (space_id,))]
            db.execute("DELETE FROM space_invite_delivery WHERE id IN (SELECT id FROM space_invites WHERE space=?)", (space_id,))
            for table in ("space_invites", "space_projects", "space_members", "space_accounts"):
                db.execute(f"DELETE FROM {table} WHERE space=?", (space_id,))
            db.execute("DELETE FROM spaces WHERE id=?", (space_id,))
            for tid in [tid for tid, tr in self.transfers.items() if tr["space"] == space_id]:
                del self.transfers[tid]
            self.pull_by_id = {k: r for k, r in self.pull_by_id.items() if r["space"] != space_id}
            for mid in mids:
                self.pull_queues.pop(mid, None)
                self.member_heartbeat_s.pop(mid, None)
                self._wake_member_locked(mid)
            self.stored.pop(space_id, None)
        shutil.rmtree(self.space_root(space_id), ignore_errors=True)
        for p in pubs:
            shutil.rmtree(reg.root(p), ignore_errors=True)
        handler.reply(200, {"ok": True})
        return True

    # ---------------- Heartbeat, Offline, Devices ----------------

    def _heartbeat(self, handler, auth):
        if not auth["member"]:
            handler.reply(409, {"error": "enroll_required"})
            return True
        b = handler.json_body() if handler.headers.get("Content-Length", "0") != "0" else {}
        if b is None:
            handler.reply(400, {"error": "bad request"})
            return True
        now_ts = time.time()
        with self.lock, self.registry.db:
            db = self.registry.db
            m = db.execute("SELECT * FROM space_members WHERE id=? AND revoked=0", (auth["member"],)).fetchone()
            if not m:
                handler.reply(401, {"error": "revoked"})
                return True
            name = _label(b.get("name"), m["name"], 64)
            kind = b.get("kind") if b.get("kind") in ("macmini", "macbook", "imac", "mac", "ipad", "iphone") else m["kind"]
            shares = (1 if b["sharesProjects"] else 0) if isinstance(b.get("sharesProjects"), bool) else m["shares_projects"]
            vols = m["volumes"]
            if isinstance(b.get("volumes"), list):
                clean_vols = [_label(v, "", 120) for v in b["volumes"][:32] if isinstance(v, str)]
                vols = json.dumps([v for v in clean_vols if v], ensure_ascii=False)
            lan_host, lan_port, lan_pin = m["lan_host"], m["lan_port"], m["lan_pin"]
            if "lan" in b:
                lan = b["lan"]
                if lan is None:
                    lan_host = lan_port = lan_pin = None
                elif isinstance(lan, dict):
                    h = _label(lan.get("host"), "", 253)
                    pt = lan.get("port")
                    pn = _label(lan.get("pin"), "", 64)
                    if h and type(pt) is int and 1 <= pt <= 65535 and pn:
                        lan_host, lan_port, lan_pin = h, pt, pn
            pub_id = m["publisher_id"]
            if isinstance(b.get("publisherId"), str) and SPACE_ID_RE.fullmatch(b["publisherId"]):
                prow = db.execute("SELECT id FROM publishers WHERE id=?", (b["publisherId"],)).fetchone()
                if prow and self.space_for_publisher_locked(b["publisherId"]) == auth["space"]:
                    pub_id = b["publisherId"]
            hb = b.get("heartbeatSec")
            if isinstance(hb, (int, float)) and not isinstance(hb, bool) and 2 <= hb <= 60:
                self.member_heartbeat_s[m["id"]] = float(hb)
            db.execute(
                """UPDATE space_members SET name=?, kind=?, shares_projects=?, volumes=?,
                   lan_host=?, lan_port=?, lan_pin=?, publisher_id=?, last_seen=?, offline_at=NULL WHERE id=?""",
                (name, kind, shares, vols, lan_host, lan_port, lan_pin, pub_id, now_ts, m["id"]),
            )
            pending = sum(1 for r in self.pull_queues.get(m["id"], []) if r["state"] == "queued")
            window = self._online_window_for_locked(m["id"])
            self._wake_member_locked(m["id"])
        handler.reply(200, {"ok": True, "serverTime": now_ts, "pendingPulls": pending, "onlineWindowSec": window})
        return True

    def _offline(self, handler, auth):
        if not auth["member"]:
            handler.reply(200, {"ok": True})
            return True
        now_ts = time.time()
        mid = auth["member"]
        with self.lock, self.registry.db:
            self.registry.db.execute("UPDATE space_members SET offline_at=? WHERE id=?", (now_ts, mid))
            # Immediately fail any queued pulls waiting on this origin so clients get instant offline status.
            for r in self.pull_queues.get(mid, []):
                if r["state"] in ("queued", "taken"):
                    r["state"] = "failed"
                    r["reply"] = {"ok": False, "code": 409, "error": "origin_offline"}
            for tr in self.transfers.values():
                if tr["origin"] == mid and tr["state"] == "waiting":
                    tr["state"] = "failed"
                    tr["error"] = {"code": "origin_offline", "message": "源设备已离线"}
                    tr["updated"] = now_ts
            self._wake_member_locked(mid)
            self.cond.notify_all()
        handler.reply(200, {"ok": True})
        return True

    def _list_devices(self, handler, auth, relay_mod):
        now_ts = time.time()
        space_id = auth["space"]
        with self.lock, self.registry.db:
            db = self.registry.db
            members = [
                self._member_dict_locked(r, now_ts)
                for r in db.execute("SELECT * FROM space_members WHERE space=? AND revoked=0 ORDER BY created", (space_id,))
            ]
            pubs = []
            for p in db.execute("""SELECT p.id, p.name FROM publishers p JOIN publisher_spaces s ON s.publisher=p.id
                                   WHERE s.space=? ORDER BY p.created""", (space_id,)):
                root = self.registry.root(p["id"])
                w = _read_json(os.path.join(root, "worker.json"), {}) or {}
                seen = w.get("seen")
                pubs.append({
                    "id": p["id"],
                    "name": w.get("name") or p["name"],
                    "kind": w.get("kind", "mac"),
                    "online": seen is not None and now_ts - seen <= 180,
                    "lastSeen": seen,
                    "platforms": list(w.get("platforms", relay_mod.LEGACY_MAC_PLATFORMS)),
                })
            lan_key = self._ensure_space_lan_key_locked(space_id)
        handler.reply(200, {"space": space_id, "self": auth["member"], "lanKey": lan_key, "devices": members, "publishers": pubs,
                            "quota": self._quota(auth, relay_mod)})
        return True

    # ---------------- Projects & Packed Thumbnails ----------------

    def _put_project(self, handler, auth, pid):
        if not auth["member"]:
            handler.reply(409, {"error": "enroll_required"})
            return True
        raw = handler.body(MAX_CATALOG_BYTES)
        if raw is None:
            handler.reply(400, {"error": "bad body"})
            return True
        if handler.headers.get("Content-Encoding", "").lower() == "gzip":
            # Unpacked a block at a time and stopped past the limit: a few MB can unpack to gigabytes.
            d = zlib.decompressobj(16 + zlib.MAX_WBITS)
            try:
                raw_json = d.decompress(raw, MAX_CATALOG_BYTES + 1)
                if len(raw_json) <= MAX_CATALOG_BYTES and not d.eof:
                    raw_json += d.flush(MAX_CATALOG_BYTES + 1 - len(raw_json))
            except zlib.error:
                handler.reply(400, {"error": "bad gzip"})
                return True
            if len(raw_json) > MAX_CATALOG_BYTES or d.unconsumed_tail:
                handler.reply(413, {"error": "too large"})
                return True
            gz_bytes = raw
        else:
            raw_json = raw
            gz_bytes = gzip.compress(raw_json, compresslevel=5)
        try:
            doc = json.loads(raw_json)
        except ValueError:
            handler.reply(400, {"error": "bad json"})
            return True
        if not isinstance(doc, dict) or not isinstance(doc.get("name"), str):
            handler.reply(400, {"error": "bad project"})
            return True

        space_id = auth["space"]
        mid = auth["member"]
        rev = int(doc.get("revision") or 1)
        items = doc.get("items") if isinstance(doc.get("items"), list) else []
        collections = doc.get("collections") if isinstance(doc.get("collections"), list) else []
        drafts = doc.get("drafts") if isinstance(doc.get("drafts"), list) else []
        video_count = sum(1 for it in items if isinstance(it, dict) and it.get("duration") is not None)
        cover_item = doc.get("coverItem")
        if not isinstance(cover_item, str) and items and isinstance(items[0], dict):
            cover_item = items[0].get("id")
        if not isinstance(cover_item, str):
            cover_item = None
        vols = doc.get("volumes") if isinstance(doc.get("volumes"), list) else []
        vols_json = json.dumps([_label(v, "", 120) for v in vols[:16] if isinstance(v, str)], ensure_ascii=False)
        pname = _label(doc.get("name"), "未命名项目", 120)
        now_ts = time.time()

        with self.lock, self.registry.db:
            db = self.registry.db
            existing = db.execute("SELECT origin_member, thumb_bundles FROM space_projects WHERE id=? AND space=?",
                                  (pid, space_id)).fetchone()
            if existing and existing["origin_member"] != mid:
                handler.reply(403, {"error": "not project origin"})
                return True
            if not self._write_long_term_locked(handler, space_id, os.path.join(self.project_dir(space_id, pid), "catalog.json.gz"), gz_bytes):
                return True
            bundles = existing["thumb_bundles"] if existing else 0
            db.execute(
                """INSERT INTO space_projects(id,space,origin_member,name,revision,item_count,video_count,
                   collection_count,draft_count,cover_item,thumb_bundles,volumes,updated,deleted)
                   VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,0)
                   ON CONFLICT(space, id) DO UPDATE SET name=excluded.name, revision=excluded.revision,
                   item_count=excluded.item_count, video_count=excluded.video_count,
                   collection_count=excluded.collection_count, draft_count=excluded.draft_count,
                   cover_item=excluded.cover_item, volumes=excluded.volumes, updated=excluded.updated, deleted=0""",
                (pid, space_id, mid, pname, rev, len(items), video_count, len(collections),
                 len(drafts), cover_item, bundles, vols_json, now_ts),
            )
            db.execute("UPDATE space_members SET last_seen=?, offline_at=NULL WHERE id=?", (now_ts, mid))
        handler.reply(200, {"ok": True, "id": pid, "revision": rev, "bytes": len(gz_bytes)})
        return True

    def _delete_project(self, handler, auth, pid):
        if not auth["member"]:
            handler.reply(403, {"error": "forbidden"})
            return True
        space_id = auth["space"]
        with self.lock, self.registry.db:
            db = self.registry.db
            row = db.execute("SELECT origin_member FROM space_projects WHERE id=? AND space=?", (pid, space_id)).fetchone()
            if not row:
                handler.reply(404, {"error": "not found"})
                return True
            if row["origin_member"] != auth["member"]:
                handler.reply(403, {"error": "not project origin"})
                return True
            # Its pictures go with it below: shared again, it counts none until its device sends them again.
            db.execute("UPDATE space_projects SET deleted=1, thumb_bundles=0, updated=? WHERE id=? AND space=?", (time.time(), pid, space_id))
        shutil.rmtree(self.project_dir(space_id, pid), ignore_errors=True)
        handler.reply(200, {"ok": True})
        return True

    def _list_projects(self, handler, auth, query):
        now_ts = time.time()
        space_id = auth["space"]
        since = 0.0
        if "since" in query:
            try:
                since = float(query["since"][0])
            except ValueError:
                pass
        with self.lock, self.registry.db:
            db = self.registry.db
            members = {
                r["id"]: self._member_dict_locked(r, now_ts)
                for r in db.execute("SELECT * FROM space_members WHERE space=? AND revoked=0", (space_id,))
            }
            rows = db.execute(
                """SELECT * FROM space_projects WHERE space=? AND deleted=0 AND updated>=?
                   ORDER BY updated DESC""",
                (space_id, since),
            ).fetchall()
            out = []
            for r in rows:
                origin = members.get(r["origin_member"])
                if not origin or not origin["sharesProjects"]:
                    continue
                vols = []
                if r["volumes"]:
                    try:
                        vols = json.loads(r["volumes"])
                    except ValueError:
                        pass
                out.append({
                    "id": r["id"],
                    "name": r["name"],
                    "originMember": r["origin_member"],
                    "origin": origin,
                    "revision": r["revision"],
                    "itemCount": r["item_count"],
                    "videoCount": r["video_count"],
                    "collectionCount": r["collection_count"],
                    "draftCount": r["draft_count"],
                    "coverItem": r["cover_item"],
                    "thumbBundles": r["thumb_bundles"],
                    "volumes": vols,
                    "updated": r["updated"],
                })
        handler.reply(200, {"space": space_id, "serverTime": now_ts, "projects": out})
        return True

    def _get_project(self, handler, auth, pid):
        space_id = auth["space"]
        now_ts = time.time()
        with self.lock, self.registry.db:
            db = self.registry.db
            row = db.execute("SELECT * FROM space_projects WHERE id=? AND space=? AND deleted=0",
                             (pid, space_id)).fetchone()
            if not row:
                handler.reply(404, {"error": "not found"})
                return True
            etag = f'"{pid}-{row["revision"]}"'
            if handler.headers.get("If-None-Match") == etag:
                handler.send_response(304)
                handler.send_header("ETag", etag)
                handler.send_header("Content-Length", "0")
                handler.end_headers()
                return True
            origin_row = db.execute("SELECT * FROM space_members WHERE id=?", (row["origin_member"],)).fetchone()
            origin = self._member_dict_locked(origin_row, now_ts) if origin_row else None
            rev = row["revision"]
            bundles = row["thumb_bundles"]
        cat_path = os.path.join(self.project_dir(space_id, pid), "catalog.json.gz")
        if not os.path.isfile(cat_path):
            handler.reply(404, {"error": "catalog missing"})
            return True
        with open(cat_path, "rb") as f:
            gz_bytes = f.read()
        accept_gz = "gzip" in handler.headers.get("Accept-Encoding", "").lower()
        data = gz_bytes if accept_gz else gzip.decompress(gz_bytes)
        handler.send_response(200)
        handler.send_header("Content-Type", "application/json")
        if accept_gz:
            handler.send_header("Content-Encoding", "gzip")
        handler.send_header("ETag", etag)
        handler.send_header("X-Project-Revision", str(rev))
        handler.send_header("X-Thumb-Bundles", str(bundles))
        if origin:
            handler.send_header("X-Origin-Online", "1" if origin["online"] else "0")
        handler.send_header("Content-Length", str(len(data)))
        handler.send_header("Cache-Control", "no-cache")
        handler.end_headers()
        handler.wfile.write(data)
        return True

    def _put_thumb_bundle(self, handler, auth, pid, bidx):
        if not auth["member"]:
            handler.reply(403, {"error": "forbidden"})
            return True
        blob = handler.body(MAX_BUNDLE_BYTES)
        if blob is None:
            handler.reply(400, {"error": "bad bundle size"})
            return True
        parsed_idx = _parse_pfpack(blob)
        if parsed_idx is None:
            handler.reply(400, {"error": "bad pfpack"})
            return True
        space_id = auth["space"]
        with self.lock, self.registry.db:
            db = self.registry.db
            row = db.execute("SELECT origin_member, thumb_bundles FROM space_projects WHERE id=? AND space=? AND deleted=0",
                             (pid, space_id)).fetchone()
            if not row:
                handler.reply(404, {"error": "no such project"})
                return True
            if row["origin_member"] != auth["member"]:
                handler.reply(403, {"error": "not project origin"})
                return True
            tdir = os.path.join(self.project_dir(space_id, pid), "thumbs")
            if not self._write_long_term_locked(handler, space_id, os.path.join(tdir, f"b_{bidx}.pfpack"), blob):
                return True
            idx_path = os.path.join(tdir, "index.json")
            full_idx = _read_json(idx_path, {}) or {}
            # Remove stale entries belonging to this bundle index before updating.
            full_idx = {k: v for k, v in full_idx.items() if not (isinstance(v, list) and len(v) == 3 and v[0] == bidx)}
            for item_id, (off, length) in parsed_idx.items():
                full_idx[item_id] = [bidx, off, length]
            _write_json(idx_path, full_idx)
            new_count = max(row["thumb_bundles"], bidx + 1)
            db.execute("UPDATE space_projects SET thumb_bundles=?, updated=? WHERE id=? AND space=?",
                       (new_count, time.time(), pid, space_id))
        handler.reply(200, {"ok": True, "bundle": bidx, "count": len(parsed_idx), "bytes": len(blob)})
        return True

    def _get_thumb_bundle(self, handler, auth, pid, bidx):
        space_id = auth["space"]
        with self.lock, self.registry.db:
            row = self.registry.db.execute(
                "SELECT id FROM space_projects WHERE id=? AND space=? AND deleted=0", (pid, space_id)
            ).fetchone()
            if not row:
                handler.reply(404, {"error": "not found"})
                return True
        bpath = os.path.join(self.project_dir(space_id, pid), "thumbs", f"b_{bidx}.pfpack")
        if not os.path.isfile(bpath):
            handler.reply(404, {"error": "no such bundle"})
            return True
        st = os.stat(bpath)
        etag = f'"b{bidx}-{st.st_size}-{int(st.st_mtime_ns)}"'
        if handler.headers.get("If-None-Match") == etag:
            handler.send_response(304)
            handler.send_header("ETag", etag)
            handler.send_header("Content-Length", "0")
            handler.end_headers()
            return True
        with open(bpath, "rb") as f:
            data = f.read()
        handler.send_response(200)
        handler.send_header("Content-Type", "application/octet-stream")
        handler.send_header("ETag", etag)
        handler.send_header("Content-Length", str(len(data)))
        handler.send_header("Cache-Control", "private, max-age=86400")
        handler.end_headers()
        handler.wfile.write(data)
        return True

    def _get_single_thumb(self, handler, auth, pid, item_id):
        space_id = auth["space"]
        with self.lock, self.registry.db:
            row = self.registry.db.execute(
                "SELECT id FROM space_projects WHERE id=? AND space=? AND deleted=0", (pid, space_id)
            ).fetchone()
            if not row:
                handler.reply(404, {"error": "not found"})
                return True
            tdir = os.path.join(self.project_dir(space_id, pid), "thumbs")
            idx = _read_json(os.path.join(tdir, "index.json"), {}) or {}
            entry = idx.get(item_id)
        if not isinstance(entry, list) or len(entry) != 3:
            handler.reply(404, {"error": "thumb not found"})
            return True
        bidx, off, length = entry
        bpath = os.path.join(tdir, f"b_{bidx}.pfpack")
        try:
            with open(bpath, "rb") as f:
                f.seek(off)
                data = f.read(length)
        except OSError:
            handler.reply(404, {"error": "bundle missing"})
            return True
        if len(data) != length:
            handler.reply(404, {"error": "thumb truncated"})
            return True
        handler.reply(200, data, "image/jpeg", cache_control="private, max-age=86400")
        return True

    # ---------------- Zero-Poll Origin Long-Poll ----------------

    def _pull_wait(self, handler, auth, query):
        if not auth["member"]:
            handler.reply(409, {"error": "enroll_required"})
            return True
        mid = auth["member"]
        # Consume optional empty/small body
        if handler.headers.get("Content-Length", "0") != "0":
            handler.body(4096)
        wait_s = PULL_WAIT_MAX_S
        if "timeout" in query:
            try:
                wait_s = max(1.0, min(PULL_WAIT_MAX_S, float(query["timeout"][0])))
            except ValueError:
                pass
        with self.cond:
            with self.registry.db:
                self.registry.db.execute(
                    "UPDATE space_members SET last_seen=?, offline_at=NULL WHERE id=?", (time.time(), mid)
                )
            self._prune_pulls_locked(mid)

            def pop_ready():
                mrow = self.registry.db.execute(
                    "SELECT last_seen, offline_at, revoked FROM space_members WHERE id=?", (mid,)
                ).fetchone()
                if not mrow or mrow["revoked"]:
                    return "offline"
                off = mrow["offline_at"]
                seen = mrow["last_seen"] or 0
                if off is not None and off >= seen:
                    return "offline"
                q = self.pull_queues.get(mid, [])
                ready = [r for r in q if r["state"] == "queued"]
                if not ready:
                    return None
                batch = ready[:8]
                for r in batch:
                    r["state"] = "taken"
                return [
                    {"id": r["id"], "kind": r["kind"], "requester": r["requester"], "payload": r["payload"]}
                    for r in batch
                ]

            w = self.pull_waits.get(mid)
            if w is None:
                w = self.pull_waits[mid] = {"cond": threading.Condition(self.lock), "n": 0}
            if w["n"] >= PULLS_PER_MEMBER:
                handler.close_connection = True
                handler.reply(429, {"error": "too many waits"})
                return True
            w["n"] += 1
            try:
                items = w["cond"].wait_for(pop_ready, wait_s)
            finally:
                w["n"] -= 1
                if not w["n"] and self.pull_waits.get(mid) is w:
                    del self.pull_waits[mid]
        if not items or items == "offline":
            handler.reply(204)
        else:
            handler.reply(200, {"requests": items})
        return True

    def _pull_reply(self, handler, auth, req_id):
        if not auth["member"]:
            handler.reply(403, {"error": "forbidden"})
            return True
        b = handler.json_body(2 * 1024 * 1024)
        if b is None:
            handler.reply(400, {"error": "bad reply"})
            return True
        with self.cond:
            req = self.pull_by_id.get(req_id)
            if not req or req["origin"] != auth["member"]:
                handler.reply(404, {"error": "no such request"})
                return True
            req["reply"] = b
            req["state"] = "done" if b.get("ok") else "failed"
            self.cond.notify_all()
        handler.reply(200, {"ok": True})
        return True

    # ---------------- Synchronous Rendezvous Media & Async Transfers ----------------

    def _check_origin_online_locked(self, space_id, origin_id):
        m = self.registry.db.execute(
            "SELECT * FROM space_members WHERE id=? AND space=? AND revoked=0", (origin_id, space_id)
        ).fetchone()
        if not m:
            return None, (404, {"error": "origin_not_found"})
        if not self._member_online_locked(m):
            return m, (409, {"error": "origin_offline", "name": m["name"], "lastSeen": m["last_seen"]})
        return m, None

    def _get_media_rendezvous(self, handler, auth, origin_id, pid, item_id, query):
        """Synchronous Rendezvous GET for fast preview/zoom JPEGs.
        Wakes origin immediately, streams bytes to client, then IMMEDIATELY deletes server temp file.
        """
        if not PROJECT_ID_RE.fullmatch(pid) or not _valid_item_id(item_id):
            handler.reply(400, {"error": "bad params"})
            return True
        tier = (query.get("tier") or ["preview"])[0]
        if tier not in ("preview", "zoom", "thumb"):
            handler.reply(400, {"error": "use POST /media/request for large transfers"})
            return True
        max_px = 1600 if tier == "preview" else (2800 if tier == "zoom" else 420)
        if "maxPixel" in query:
            try:
                max_px = max(120, min(4096, int(query["maxPixel"][0])))
            except ValueError:
                pass

        space_id = auth["space"]
        tid = _new_id("tr_")
        now_ts = time.time()
        with self.cond:
            _, err = self._check_origin_online_locked(space_id, origin_id)
            if err:
                handler.reply(*err)
                return True
            tr = {
                "id": tid,
                "space": space_id,
                "origin": origin_id,
                "requester": auth["member"],
                "projectId": pid,
                "itemId": item_id,
                "tier": tier,
                "state": "waiting",
                "file": None,
                "bytes": 0,
                "sha256": None,
                "contentType": "image/jpeg",
                "filename": None,
                "error": None,
                "created": now_ts,
                "updated": now_ts,
            }
            self.transfers[tid] = tr
            self._enqueue_pull_locked(
                space_id,
                origin_id,
                auth["member"],
                "media",
                {"transferId": tid, "projectId": pid, "itemId": item_id, "tier": tier, "maxPixel": max_px},
                ttl=RENDEZVOUS_WAIT_S,
            )
            self.cond.wait_for(lambda: tr["state"] != "waiting", RENDEZVOUS_WAIT_S)
            state = tr["state"]
            fpath = tr["file"]
            ctype = tr["contentType"] or "image/jpeg"
            sha = tr["sha256"]
            err_obj = tr["error"]

        if state == "ready" and fpath and os.path.isfile(fpath):
            with open(fpath, "rb") as f:
                data = f.read()
            # Delete from server disk BEFORE writing the HTTP response so zero transient
            # bytes remain on disk by the time the client receives the payload.
            with self.lock:
                tr["state"] = "deleted"
                tr["updated"] = time.time()
                self.transfers.pop(tid, None)
            self._delete_transfer_files(space_id, tid)
            handler.send_response(200)
            handler.send_header("Content-Type", ctype)
            handler.send_header("Content-Length", str(len(data)))
            if sha:
                handler.send_header("X-Content-SHA256", sha)
            handler.send_header("Cache-Control", "no-store")
            handler.end_headers()
            handler.wfile.write(data)
            return True

        with self.lock:
            self.transfers.pop(tid, None)
        self._delete_transfer_files(space_id, tid)
        if state == "failed" and err_obj:
            status = 409 if err_obj.get("code") in ("origin_offline", "volume_unmounted") else 404
            handler.reply(status, err_obj)
        else:
            handler.reply(504, {"error": "origin_timeout", "message": "源设备未及时响应"})
        return True

    def _request_media(self, handler, auth):
        b = handler.json_body()
        if b is None:
            handler.reply(400, {"error": "bad request"})
            return True
        origin_id = b.get("origin")
        pid = b.get("projectId")
        item_id = b.get("itemId")
        tier = b.get("tier", "original")
        if (not isinstance(origin_id, str) or not isinstance(pid, str) or not PROJECT_ID_RE.fullmatch(pid)
                or not _valid_item_id(item_id)
                or tier not in ("original", "video_proxy", "preview", "zoom")):
            handler.reply(400, {"error": "bad media request"})
            return True
        max_px = b.get("maxPixel")
        space_id = auth["space"]
        tid = _new_id("tr_")
        now_ts = time.time()
        with self.cond:
            _, err = self._check_origin_online_locked(space_id, origin_id)
            if err:
                handler.reply(*err)
                return True
            tr = {
                "id": tid,
                "space": space_id,
                "origin": origin_id,
                "requester": auth["member"],
                "projectId": pid,
                "itemId": item_id,
                "tier": tier,
                "state": "waiting",
                "file": None,
                "bytes": 0,
                "sha256": None,
                "contentType": "application/octet-stream",
                "filename": None,
                "error": None,
                "created": now_ts,
                "updated": now_ts,
            }
            self.transfers[tid] = tr
            payload = {"transferId": tid, "projectId": pid, "itemId": item_id, "tier": tier}
            if type(max_px) is int and 120 <= max_px <= 8192:
                payload["maxPixel"] = max_px
            self._enqueue_pull_locked(space_id, origin_id, auth["member"], "media", payload, ttl=TRANSFER_TTL_S)
        handler.reply(200, {"transferId": tid, "state": "waiting"})
        return True

    def _handle_transfer(self, handler, auth, tail, query):
        tid = tail[0]
        if not SPACE_ID_RE.fullmatch(tid):
            handler.reply(400, {"error": "bad transfer id"})
            return True
        method = handler.command
        space_id = auth["space"]

        # GET /api/space/transfers/<tid>/status[?wait=25]
        if method == "GET" and len(tail) == 2 and tail[1] == "status":
            wait_s = 0.0
            if "wait" in query:
                try:
                    wait_s = max(0.0, min(40.0, float(query["wait"][0])))
                except ValueError:
                    pass
            with self.cond:
                tr = self.transfers.get(tid)
                if not tr or tr["space"] != space_id:
                    handler.reply(404, {"error": "no such transfer"})
                    return True
                if wait_s > 0 and tr["state"] == "waiting":
                    self.cond.wait_for(lambda: tr["state"] != "waiting", wait_s)
                out = {
                    "transferId": tid,
                    "state": tr["state"],
                    "bytes": tr["bytes"],
                    "sha256": tr["sha256"],
                    "contentType": tr["contentType"],
                    "filename": tr["filename"],
                    "error": tr["error"],
                }
            handler.reply(200, out)
            return True

        # GET /api/space/transfers/<tid>  (supports HTTP Range for 4-way parallel download!)
        if method == "GET" and len(tail) == 1:
            with self.lock:
                tr = self.transfers.get(tid)
                if not tr or tr["space"] != space_id:
                    handler.reply(404, {"error": "no such transfer"})
                    return True
                if tr["state"] != "ready" or not tr["file"] or not os.path.isfile(tr["file"]):
                    handler.reply(409, {"error": "not ready", "state": tr["state"]})
                    return True
                fpath = tr["file"]
                ctype = tr["contentType"] or "application/octet-stream"
            handler.send_file(fpath, ctype)
            return True

        # DELETE /api/space/transfers/<tid>  (client acks download -> immediate server delete!)
        if method == "DELETE" and len(tail) == 1:
            with self.cond:
                tr = self.transfers.get(tid)
                if not tr or tr["space"] != space_id:
                    handler.reply(404, {"error": "no such transfer"})
                    return True
                del self.transfers[tid]
                tr["state"] = "deleted"
                self.cond.notify_all()
            self._delete_transfer_files(space_id, tid)
            handler.reply(200, {"ok": True})
            return True

        # POST /api/space/transfers/<tid>/fail (origin reports missing file / unmounted SD card)
        if method == "POST" and len(tail) == 2 and tail[1] == "fail":
            b = handler.json_body() or {}
            with self.cond:
                tr = self.transfers.get(tid)
                if not tr or tr["space"] != space_id or tr["origin"] != auth["member"]:
                    handler.reply(404, {"error": "no such transfer"})
                    return True
                tr["state"] = "failed"
                tr["error"] = {
                    "code": _label(b.get("code"), "failed", 64),
                    "message": _label(b.get("message"), "原文件读取失败", 200),
                    **({"volume": _label(b.get("volume"), "", 120)} if b.get("volume") else {}),
                }
                tr["updated"] = time.time()
                self.cond.notify_all()
            self._delete_transfer_files(space_id, tid)
            handler.reply(200, {"ok": True})
            return True

        # Origin single-PUT upload: PUT /api/space/transfers/<tid>
        if method == "PUT" and len(tail) == 1:
            return self._put_transfer_whole(handler, auth, tid)

        # Origin chunked upload: GET/PUT /api/space/transfers/<tid>/parts[/<n>] + POST /complete
        if len(tail) == 2 and tail[1] == "parts" and method == "GET":
            with self.lock:
                tr = self.transfers.get(tid)
                if not tr or tr["space"] != space_id or tr["origin"] != auth["member"]:
                    handler.reply(404, {"error": "no such transfer"})
                    return True
            pdir = os.path.join(self.transfer_dir(space_id, tid), "parts")
            sizes = {}
            if os.path.isdir(pdir):
                for e in os.scandir(pdir):
                    if e.name.isdigit():
                        sizes[int(e.name)] = e.stat().st_size
            handler.reply(200, {"parts": [{"n": i, "bytes": sizes[i]} for i in sorted(sizes)]})
            return True

        if len(tail) == 3 and tail[1] == "parts" and re.fullmatch(r"[0-9]{1,4}", tail[2]) and method == "PUT":
            return self._put_transfer_part(handler, auth, tid, int(tail[2]))

        if len(tail) == 2 and tail[1] == "complete" and method == "POST":
            return self._complete_transfer(handler, auth, tid)

        handler.reply(404, {"error": "not found"})
        return True

    def _put_transfer_whole(self, handler, auth, tid):
        space_id = auth["space"]
        try:
            n = int(handler.headers.get("Content-Length") or 0)
        except ValueError:
            n = -1
        if n <= 0 or n > MAX_TRANSFER_PART:
            handler.close_connection = True
            handler.reply(400, {"error": "bad size"})
            return True
        with self.lock:
            tr = self.transfers.get(tid)
            if not tr or tr["space"] != space_id or tr["origin"] != auth["member"]:
                handler.close_connection = True
                handler.reply(404, {"error": "no such transfer"})
                return True
        refused = self._temp_room(n)
        if refused:
            handler.close_connection = True
            handler.reply(*refused)
            return True
        tdir = self.transfer_dir(space_id, tid)
        os.makedirs(tdir, exist_ok=True)
        fpath = os.path.join(tdir, "payload.bin")
        tmp = fpath + ".tmp"
        h = hashlib.sha256()
        left = n
        try:
            with open(tmp, "wb") as f:
                while left > 0:
                    chunk = handler.rfile.read(min(left, 256 * 1024))
                    if not chunk:
                        break
                    f.write(chunk)
                    h.update(chunk)
                    left -= len(chunk)
            if left != 0:
                os.remove(tmp)
                handler.reply(400, {"error": "short upload"})
                return True
            os.replace(tmp, fpath)
        except OSError as e:
            if os.path.exists(tmp):
                os.remove(tmp)
            if e.errno in (errno.ENOSPC, errno.EDQUOT):
                handler.reply(507, {"error": "insufficient storage"})
                return True
            raise

        ctype = _label(handler.headers.get("Content-Type"), "application/octet-stream", 100)
        fname = _label(urllib.parse.unquote(handler.headers.get("X-File-Name", "")), "", 180) or None
        sha = h.hexdigest()
        with self.cond:
            tr = self.transfers.get(tid)
            if not tr or tr["state"] == "deleted":
                self._delete_transfer_files(space_id, tid)
                handler.reply(410, {"error": "cancelled"})
                return True
            tr["file"] = fpath
            tr["bytes"] = n
            tr["sha256"] = sha
            tr["contentType"] = ctype
            tr["filename"] = fname
            tr["state"] = "ready"
            tr["updated"] = time.time()
            self.cond.notify_all()
        handler.reply(200, {"ok": True, "bytes": n, "sha256": sha})
        return True

    def _put_transfer_part(self, handler, auth, tid, part_idx):
        space_id = auth["space"]
        try:
            n = int(handler.headers.get("Content-Length") or 0)
        except ValueError:
            n = -1
        if n <= 0 or n > MAX_TRANSFER_PART:
            handler.close_connection = True
            handler.reply(400, {"error": "bad size"})
            return True
        with self.lock:
            tr = self.transfers.get(tid)
            if not tr or tr["space"] != space_id or tr["origin"] != auth["member"]:
                handler.close_connection = True
                handler.reply(404, {"error": "no such transfer"})
                return True
        refused = self._temp_room(n)
        if refused:
            handler.close_connection = True
            handler.reply(*refused)
            return True
        pdir = os.path.join(self.transfer_dir(space_id, tid), "parts")
        os.makedirs(pdir, exist_ok=True)
        dest = os.path.join(pdir, str(part_idx))
        tmp = dest + f".{secrets.token_hex(4)}.tmp"
        left = n
        try:
            with open(tmp, "wb") as f:
                while left > 0:
                    chunk = handler.rfile.read(min(left, 256 * 1024))
                    if not chunk:
                        break
                    f.write(chunk)
                    left -= len(chunk)
            if left != 0:
                os.remove(tmp)
                handler.reply(400, {"error": "short upload"})
                return True
            os.replace(tmp, dest)
        except OSError as e:
            if os.path.exists(tmp):
                os.remove(tmp)
            if e.errno in (errno.ENOSPC, errno.EDQUOT):
                handler.reply(507, {"error": "insufficient storage"})
                return True
            raise
        handler.reply(200, {"ok": True, "part": part_idx, "bytes": n})
        return True

    def _complete_transfer(self, handler, auth, tid):
        space_id = auth["space"]
        b = handler.json_body() or {}
        count, total = b.get("parts"), b.get("bytes")
        if type(count) is not int or not 1 <= count <= 10000 or type(total) is not int or not 1 <= total <= MAX_TRANSFER_TOTAL:
            handler.reply(400, {"error": "bad size"})
            return True
        with self.cond:
            tr = self.transfers.get(tid)
            if not tr or tr["space"] != space_id or tr["origin"] != auth["member"]:
                handler.reply(404, {"error": "no such transfer"})
                return True
            if tid in self.assembling:
                handler.reply(409, {"error": "assembling"})
                return True
            self.assembling.add(tid)
        tdir = self.transfer_dir(space_id, tid)
        pdir = os.path.join(tdir, "parts")
        fpath = os.path.join(tdir, "payload.bin")
        tmp = fpath + ".tmp"
        h = hashlib.sha256()
        try:
            written = 0
            with open(tmp, "wb") as out:
                for i in range(count):
                    pp = os.path.join(pdir, str(i))
                    if not os.path.isfile(pp):
                        handler.reply(409, {"error": f"missing part {i}"})
                        return True
                    with open(pp, "rb") as src:
                        while True:
                            chunk = src.read(1024 * 1024)
                            if not chunk:
                                break
                            out.write(chunk)
                            h.update(chunk)
                            written += len(chunk)
            if written != total:
                os.remove(tmp)
                handler.reply(400, {"error": "part total mismatch"})
                return True
            os.replace(tmp, fpath)
            shutil.rmtree(pdir, ignore_errors=True)
        finally:
            with self.cond:
                self.assembling.discard(tid)
            if os.path.exists(tmp):
                os.remove(tmp)
        sha = h.hexdigest()
        ctype = _label(b.get("contentType"), "application/octet-stream", 100)
        fname = _label(b.get("filename"), "", 180) or None
        with self.cond:
            tr = self.transfers.get(tid)
            if not tr or tr["state"] == "deleted":
                self._delete_transfer_files(space_id, tid)
                handler.reply(410, {"error": "cancelled"})
                return True
            tr["file"] = fpath
            tr["bytes"] = total
            tr["sha256"] = sha
            tr["contentType"] = ctype
            tr["filename"] = fname
            tr["state"] = "ready"
            tr["updated"] = time.time()
            self.cond.notify_all()
        handler.reply(200, {"ok": True, "bytes": total, "sha256": sha})
        return True

    # ---------------- Project Mutation (Rendezvous to Origin) ----------------

    def _mutate_project(self, handler, auth, pid):
        b = handler.json_body(2 * 1024 * 1024)
        if b is None:
            handler.reply(400, {"error": "bad mutation"})
            return True
        space_id = auth["space"]
        with self.cond:
            row = self.registry.db.execute(
                "SELECT origin_member, revision FROM space_projects WHERE id=? AND space=?",
                (pid, space_id),
            ).fetchone()
            if not row:
                handler.reply(404, {"error": "project not found"})
                return True
            origin_id = row["origin_member"]
            _, err = self._check_origin_online_locked(space_id, origin_id)
            if err:
                handler.reply(*err)
                return True
            req = self._enqueue_pull_locked(
                space_id,
                origin_id,
                auth["member"],
                "mutate",
                {"projectId": pid, "baseRevision": b.get("baseRevision"), "patch": b.get("patch")},
                ttl=MUTATE_WAIT_S,
            )
            self.cond.wait_for(lambda: req["state"] in ("done", "failed"), MUTATE_WAIT_S)
            picked_up = req["state"] != "queued"
            if req["state"] not in ("done", "failed"):
                req["state"] = "failed"
                req["reply"] = {
                    "ok": False,
                    "code": 504,
                    "error": "origin_timeout",
                    "pickedUp": picked_up,
                    "message": "源设备暂未响应修改",
                }
            state, reply = req["state"], req["reply"]
        if state == "done" and isinstance(reply, dict):
            handler.reply(200, reply)
        elif state == "failed" and isinstance(reply, dict):
            handler.reply(int(reply.get("code") or 409), reply)
        else:
            handler.reply(504, {"error": "origin_timeout", "pickedUp": picked_up, "message": "源设备暂未响应修改"})
        return True

    # ---------------- Transient Assets (Custom Watermark PNG / BGM Audio) ----------------

    # ---------------- 我的水印 (kept for good) ----------------

    def _read_marks_doc_locked(self, space_id):
        try:
            with open(self.marks_doc_path(space_id), "rb") as f:
                d = json.loads(f.read())
            return d if isinstance(d, dict) else {}
        except (OSError, ValueError):
            return {}

    def _get_marks(self, handler, auth, query):
        space_id = auth["space"]
        with self.lock:
            doc = self._read_marks_doc_locked(space_id)
        rev = int(doc.get("rev", 0)) if isinstance(doc.get("rev"), int) else 0
        since = (query.get("rev") or [""])[0]
        if since.isdigit() and int(since) == rev:
            handler.reply(200, {"rev": rev, "unchanged": True})
            return True
        merged, _ = merge_marks(doc, {})
        handler.reply(200, merged)
        return True

    def _merge_marks(self, handler, auth):
        b = handler.json_body(MAX_MARKS_DOC_BYTES)
        if b is None:
            handler.reply(400, {"error": "bad marks"})
            return True
        space_id = auth["space"]
        with self.lock:
            doc = self._read_marks_doc_locked(space_id)
            merged, changed = merge_marks(doc, b)
            if (changed or not doc) and not self._write_long_term_locked(
                    handler, space_id, self.marks_doc_path(space_id), json.dumps(merged, ensure_ascii=False).encode()):
                return True
        handler.reply(200, merged)
        return True

    def _handle_mark_file(self, handler, auth, sha):
        if not SHA256_RE.fullmatch(sha):
            handler.reply(400, {"error": "bad sha256"})
            return True
        path = self.mark_file_path(auth["space"], sha)
        method = handler.command
        if method == "HEAD" or (method == "GET" and handler.headers.get("X-Check-Only") == "1"):
            handler.reply(200, {"exists": os.path.isfile(path)})
            return True
        if method == "GET":
            if not os.path.isfile(path):
                handler.reply(404, {"error": "mark file not found"})
                return True
            handler.send_file(path, "application/octet-stream")
            return True
        if method == "PUT":
            raw = handler.body(MAX_MARK_FILE_BYTES)
            if raw is None:
                handler.reply(400, {"error": "bad mark file size"})
                return True
            if hashlib.sha256(raw).hexdigest() != sha:
                handler.reply(400, {"error": "sha256 mismatch"})
                return True
            with self.lock:
                if not self._write_long_term_locked(handler, auth["space"], path, raw):
                    return True
            handler.reply(200, {"ok": True, "bytes": len(raw)})
            return True
        handler.reply(405, {"error": "method not allowed"})
        return True

    def _handle_asset(self, handler, auth, sha):
        if not SHA256_RE.fullmatch(sha):
            handler.reply(400, {"error": "bad sha256"})
            return True
        space_id = auth["space"]
        path = self.asset_path(space_id, sha)
        method = handler.command
        if method == "HEAD" or (method == "GET" and handler.headers.get("X-Check-Only") == "1"):
            handler.reply(200, {"exists": os.path.isfile(path)})
            return True
        if method == "GET":
            if not os.path.isfile(path):
                handler.reply(404, {"error": "asset not found"})
                return True
            handler.send_file(path, "application/octet-stream")
            return True
        if method == "DELETE":
            try:
                os.remove(path)
            except FileNotFoundError:
                pass
            handler.reply(200, {"ok": True})
            return True
        if method == "PUT":
            refused = self._temp_room(int(handler.headers.get("Content-Length") or 0) if (handler.headers.get("Content-Length") or "").isdigit() else 0)
            if refused:
                handler.close_connection = True
                handler.reply(*refused)
                return True
            raw = handler.body(MAX_ASSET_BYTES)
            if raw is None:
                handler.reply(400, {"error": "bad asset size"})
                return True
            if hashlib.sha256(raw).hexdigest() != sha:
                handler.reply(400, {"error": "sha256 mismatch"})
                return True
            os.makedirs(os.path.dirname(path), exist_ok=True)
            tmp = f"{path}.{secrets.token_hex(4)}.tmp"
            with open(tmp, "wb") as f:
                f.write(raw)
            os.replace(tmp, path)
            handler.reply(200, {"ok": True, "bytes": len(raw)})
            return True
        handler.reply(405, {"error": "method not allowed"})
        return True

    # ---------------- Remote Publish Commands ----------------

    def _create_command(self, handler, auth):
        b = handler.json_body(2 * 1024 * 1024)
        if b is None:
            handler.reply(400, {"error": "bad command"})
            return True
        origin_id = b.get("origin")
        pid = b.get("projectId")
        cid = b.get("id") or _new_id("cmd_")
        if (not isinstance(origin_id, str) or not isinstance(pid, str) or not PROJECT_ID_RE.fullmatch(pid)
                or not isinstance(cid, str) or not SPACE_ID_RE.fullmatch(cid)):
            handler.reply(400, {"error": "bad command fields"})
            return True
        space_id = auth["space"]
        now_ts = time.time()
        with self.cond:
            _, err = self._check_origin_online_locked(space_id, origin_id)
            if err:
                handler.reply(*err)
                return True
            cmd = {
                "id": cid,
                "space": space_id,
                "origin": origin_id,
                "requester": auth["member"],
                "projectId": pid,
                "jobId": b.get("jobId"),
                "targetPublisher": b.get("targetPublisher"),
                "dry": b.get("dry") is True,
                "schedule": b.get("schedule"),
                "recipe": b.get("recipe"),
                "state": "queued",
                "stage": "正在通知源设备出图",
                "progress": 0.0,
                "localSelf": False,
                "platforms": {},
                "error": None,
                "created": now_ts,
                "updated": now_ts,
            }
            data = json.dumps(cmd, ensure_ascii=False).encode()
            refused = self._store_room(space_id, len(data))
            if refused:
                handler.reply(*refused)
                return True
            _write_json(self.command_path(space_id, cid), cmd)
            self.stored[space_id] = self.stored.get(space_id, 0) + len(data)
            self._enqueue_pull_locked(
                space_id,
                origin_id,
                auth["member"],
                "command",
                # Keyed as the app reads it (`RemotePublishExecutor.handleCommand`): `commandId`, not `id`.
                {"commandId": cid, **{k: cmd[k] for k in ("projectId", "jobId", "targetPublisher", "dry", "schedule", "recipe")}},
                ttl=600.0,
            )
        handler.reply(200, {"ok": True, "id": cid, "state": "queued"})
        return True

    def _get_command(self, handler, auth, cid):
        if not SPACE_ID_RE.fullmatch(cid):
            handler.reply(400, {"error": "bad id"})
            return True
        with self.lock:
            cmd = _read_json(self.command_path(auth["space"], cid))
        if not cmd:
            handler.reply(404, {"error": "not found"})
            return True
        out = {k: cmd.get(k) for k in ("id", "state", "stage", "progress", "jobId", "targetPublisher",
                                       "localSelf", "platforms", "error", "updated", "cancelRequested")}
        handler.reply(200, out)
        return True

    def _report_command(self, handler, auth, cid):
        if not SPACE_ID_RE.fullmatch(cid):
            handler.reply(400, {"error": "bad id"})
            return True
        b = handler.json_body()
        if b is None:
            handler.reply(400, {"error": "bad report"})
            return True
        p = self.command_path(auth["space"], cid)
        with self.lock:
            cmd = _read_json(p)
            if not cmd or cmd.get("origin") != auth["member"]:
                handler.reply(404, {"error": "not found"})
                return True
            if cmd.get("state") == "cancelled":
                handler.reply(409, {"error": "cancelled"})
                return True
            for k in ("state", "stage", "progress", "jobId", "localSelf", "platforms", "error"):
                if k in b:
                    cmd[k] = b[k]
            cmd["updated"] = time.time()
            _write_json(p, cmd)
            cancel_req = bool(cmd.get("cancelRequested"))
        handler.reply(200, {"ok": True, "cancelRequested": cancel_req})
        return True

    def _cancel_command(self, handler, auth, cid):
        if not SPACE_ID_RE.fullmatch(cid):
            handler.reply(400, {"error": "bad id"})
            return True
        p = self.command_path(auth["space"], cid)
        with self.cond:
            cmd = _read_json(p)
            if not cmd:
                handler.reply(404, {"error": "not found"})
                return True
            if cmd.get("state") in ("done", "failed"):
                handler.reply(409, {"error": "finished", "state": cmd["state"]})
                return True
            cmd["cancelRequested"] = True
            if cmd.get("state") == "queued":
                cmd["state"] = "cancelled"
                cmd["stage"] = "已撤回"
            cmd["updated"] = time.time()
            _write_json(p, cmd)
            self._enqueue_pull_locked(
                auth["space"], cmd["origin"], auth["member"], "cancel_command", {"commandId": cid, "jobId": cmd.get("jobId")}, ttl=120.0
            )
        handler.reply(200, {"ok": True, "state": cmd["state"]})
        return True

    # ---------------- Space Cross-Publisher Job Relay ----------------

    def _space_relay_job(self, handler, relay_mod, auth, target_pub, job_parts):
        """Allow an authenticated Space member (e.g. origin Mac Laptop) to upload & submit a job
        directly into another publisher's queue (e.g. Mac mini) in the SAME Space.
        """
        if not SPACE_ID_RE.fullmatch(target_pub):
            handler.reply(400, {"error": "bad publisher"})
            return True
        with self.lock, self.registry.db:
            prow = self.registry.db.execute("SELECT id FROM publishers WHERE id=?", (target_pub,)).fetchone()
            if not prow or self.space_for_publisher_locked(target_pub) != auth["space"]:
                handler.reply(403, {"error": "publisher not in space"})
                return True
        # Bind handler to target publisher and reuse relay.py's battle-tested job handlers!
        handler.pub = target_pub
        handler.device = auth["member"] or auth["device"] or "space"
        handler.root = self.registry.root(target_pub)
        handler.jobs = os.path.join(handler.root, "jobs")
        handler.caps = os.path.join(handler.root, "captions")
        handler.worker = os.path.join(handler.root, "worker.json")
        # Override device_revoked check for space-authorized submission (already checked in auth_locked)
        orig_revoked = handler.device_revoked
        handler.device_revoked = lambda: False
        try:
            method = handler.command
            if method == "PUT":
                part_file = relay_mod.file_parts_route(job_parts, "parts", 6)
                if part_file and re.fullmatch(r"[0-9]{1,4}", job_parts[5]):
                    handler.upload(job_parts[1], part_file, part=int(job_parts[5]))
                    return True
                if len(job_parts) == 4 and job_parts[0] == "jobs" and relay_mod.ID_RE.fullmatch(job_parts[1]) and job_parts[2] == "files":
                    if relay_mod.valid_upload_file(job_parts[3]):
                        handler.upload(job_parts[1], job_parts[3])
                        return True
            elif method == "GET":
                part_file = relay_mod.file_parts_route(job_parts, "parts")
                if part_file:
                    with self.lock:
                        error = handler.upload_error(job_parts[1])
                        if not error:
                            sizes = relay_mod.part_sizes(os.path.join(handler.jobs, job_parts[1]), part_file)
                    if error:
                        handler.reply(*error)
                    else:
                        handler.reply(200, {"parts": [{"n": i, "bytes": sizes[i]} for i in sorted(sizes)]})
                    return True
                if len(job_parts) == 2 and job_parts[0] == "jobs" and relay_mod.ID_RE.match(job_parts[1]):
                    fp = os.path.join(handler.jobs, job_parts[1], "status.json")
                    with self.lock:
                        st = relay_mod.read_json(fp)
                        w = relay_mod.read_json(handler.worker, {}) or {}
                        if relay_mod.expire(st, w.get("seen", 0)):
                            relay_mod.write_json(fp, st)
                        if st:
                            st = handler.with_queue(job_parts[1], st, w)
                    handler.reply(200, st) if st else handler.reply(404, {"error": "no such job"})
                    return True
            elif method == "POST":
                complete_file = relay_mod.file_parts_route(job_parts, "complete")
                if complete_file:
                    handler.complete_file(job_parts[1], complete_file)
                    return True
                if len(job_parts) == 2 and job_parts[0] == "jobs" and relay_mod.ID_RE.match(job_parts[1]):
                    m = handler.json_body()
                    if m is None:
                        handler.reply(400, {"error": "bad manifest"})
                        return True
                    handler.submit(job_parts[1], m)
                    return True
            elif method == "DELETE":
                if len(job_parts) == 2 and job_parts[0] == "jobs" and relay_mod.ID_RE.match(job_parts[1]):
                    fp = os.path.join(handler.jobs, job_parts[1], "status.json")
                    with self.lock:
                        st = relay_mod.read_json(fp)
                        if not st:
                            handler.reply(404, {"error": "no such job"})
                            return True
                        if st.get("state") == "cancelled":
                            handler.reply(200, {"ok": True})
                            return True
                        if st.get("state") in ("done", "failed"):
                            handler.reply(409, {"error": "finished", "state": st["state"]})
                            return True
                        if not relay_mod.cancel_job(fp, st):
                            can = "cancel" in (relay_mod.read_json(handler.worker, {}) or {}).get("capabilities", [])
                            if relay_mod.request_cancel(fp, st, can):
                                handler.reply(202, {"ok": True, "cancelling": True})
                                return True
                            handler.reply(409, {"error": "already started"})
                            return True
                    handler.reply(200, {"ok": True})
                    return True
            handler.reply(404, {"error": "not found"})
            return True
        finally:
            handler.device_revoked = orig_revoked
