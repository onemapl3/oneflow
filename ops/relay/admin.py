#!/usr/bin/env python3
"""A look at the relay's spaces, run on the server as root. Shows no names and no keys.

  admin.py spaces           one line (JSON) per space: id, made, by Apple sign-in or not, stopped or not, devices in it,
                            发布机, paired phones, projects, this month's traffic, long-term storage, last seen
  admin.py summary          the totals for the daily look: spaces made by others, spaces signed up against the line,
                            traffic, storage, the disk, the machine's month, the five spaces that moved the most
  admin.py disable <space>  stop a space now (every key of it answers 「这个空间已被停用。」); nothing of it is deleted
  admin.py enable <space>   let it work again

The owner's space is counted the same way (`default`: true) and can't be stopped: count it before and after putting a
new relay in place. disable/enable are the only writes; they take effect on the next request without a restart.

PUBFLOW_RELAY_DATA is the relay's data (default /var/lib/pubflow-relay); PUBFLOW_TRAFFIC_FILE the guard's month
(default /run/pubflow-traffic.json).
"""
import json
import os
import time
import shutil
import sqlite3
import sys
from datetime import datetime, timezone

DATA = os.environ.get("PUBFLOW_RELAY_DATA", "/var/lib/pubflow-relay")
TRAFFIC_FILE = os.environ.get("PUBFLOW_TRAFFIC_FILE", "/run/pubflow-traffic.json")


def read_json(path):
    try:
        with open(path) as f:
            return json.load(f)
    except (OSError, ValueError):
        return {}


def tree_bytes(path):
    total = 0
    for root, _, files in os.walk(path):
        for name in files:
            try:
                total += os.path.getsize(os.path.join(root, name))
            except OSError:
                pass
    return total


def connect(write=False):
    path = os.path.join(DATA, "registry.sqlite3")
    db = sqlite3.connect(path, timeout=10) if write else sqlite3.connect("file:%s?mode=ro" % path, uri=True)
    db.row_factory = sqlite3.Row
    return db


def columns(db, table):
    return {r["name"] for r in db.execute(f"PRAGMA table_info({table})")}


def spaces():
    db = connect()
    default = (db.execute("SELECT value FROM meta WHERE key='default_space'").fetchone() or [None])[0]
    usage = read_json(os.path.join(DATA, "usage.json"))
    month = usage.get("bytes", {}) if usage.get("month") == datetime.now(timezone.utc).strftime("%Y-%m") else {}
    one = lambda sql, sid: db.execute(sql, (sid,)).fetchone()[0]
    signed = "space_accounts" in {r[0] for r in db.execute("SELECT name FROM sqlite_master WHERE type='table'")}
    stops = "disabled" in columns(db, "spaces")
    for s in db.execute(f"""SELECT s.id, s.created, {'s.disabled' if stops else 'NULL'} AS disabled,
                            {'a.subject' if signed else 'NULL'} AS subject FROM spaces s
                            {'LEFT JOIN space_accounts a ON a.space=s.id' if signed else ''} ORDER BY s.created"""):
        sid = s["id"]
        yield {
            "space": sid,
            "default": sid == default,
            "made": datetime.fromtimestamp(s["created"], timezone.utc).strftime("%Y-%m-%d %H:%M"),
            "apple": s["subject"] is not None,
            "disabled": s["disabled"] is not None,
            "devices": one("SELECT COUNT(*) FROM space_members WHERE space=? AND revoked=0", sid),
            "publishers": one("SELECT COUNT(*) FROM publisher_spaces WHERE space=?", sid),
            "phones": one("""SELECT COUNT(*) FROM devices d JOIN publisher_spaces p ON d.publisher=p.publisher
                             WHERE p.space=? AND d.revoked=0""", sid),
            "projects": one("SELECT COUNT(*) FROM space_projects WHERE space=? AND deleted=0", sid),
            # A space made by Apple sign-in counts to its account (space.py space_state_locked).
            "used": month.get("u_" + s["subject"][:16] if s["subject"] else sid, 0),
            "stored": tree_bytes(os.path.join(DATA, "spaces", sid)),
            "lastSeen": one("SELECT MAX(last_seen) FROM space_members WHERE space=?", sid),
        }


def stop(sid, on):
    db = connect(write=True)
    default = (db.execute("SELECT value FROM meta WHERE key='default_space'").fetchone() or [None])[0]
    if sid == default:
        sys.exit("the owner's space can't be stopped")
    with db:
        n = db.execute("UPDATE spaces SET disabled=? WHERE id=?", (time.time() if on else None, sid)).rowcount
    if not n:
        sys.exit("no such space: " + sid)
    print(json.dumps({"space": sid, "disabled": on}))


def main():
    what = sys.argv[1] if len(sys.argv) > 1 else ""
    if what in ("disable", "enable") and len(sys.argv) == 3:
        stop(sys.argv[2], what == "disable")
    elif what == "spaces":
        for s in spaces():
            print(json.dumps(s))
    elif what == "summary":
        all_ = list(spaces())
        disk = shutil.disk_usage(DATA)
        print(json.dumps({
            "spacesByOthers": sum(not s["default"] for s in all_),
            "signedUp": sum(s["apple"] for s in all_),
            "signUpLine": int(os.environ.get("PUBFLOW_SPACES_MAX") or 300),
            "disabled": [s["space"] for s in all_ if s["disabled"]],
            "owner": next(({k: s[k] for k in ("devices", "publishers", "phones", "projects")} for s in all_ if s["default"]), None),
            "used": sum(s["used"] for s in all_),
            "stored": sum(s["stored"] for s in all_),
            "diskFree": disk.free,
            "diskTotal": disk.total,
            "machineMonth": read_json(TRAFFIC_FILE),
            "mostUsed": [{k: s[k] for k in ("space", "used", "stored")}
                         for s in sorted(all_, key=lambda s: -s["used"])[:5]],
        }, indent=1))
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main()
