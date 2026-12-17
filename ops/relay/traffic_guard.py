#!/usr/bin/env python3
"""The official relay's month on its network card.

A hosting plan (Lightsail, for one) counts what goes in and out of the instance against the plan's monthly transfer
allowance (a calendar month in UTC, the first one prorated from the day the instance was made) and bills what goes out
past it. Run by
traffic-guard.timer as root every minute, this keeps the month's count across reboots and writes it to
PUBFLOW_TRAFFIC_FILE, where relay.py stops taking uploads at 90%. At 98% it stops the doors in front of the relay (caddy
and the Cloudflare tunnel, PUBFLOW_STOP_UNITS) and keeps them stopped until the month turns, then starts them again: one
started again in between (a reboot, by hand) is stopped again within a minute. To let it serve past 98% on purpose,
raise PUBFLOW_STOP_AT.

Settings: PUBFLOW_ALLOWANCE_GB (the plan's, e.g. 2000), PUBFLOW_SINCE (when the instance was made, ISO 8601 UTC),
PUBFLOW_STOP_AT (the share of the allowance at which the doors are stopped, 0.98), PUBFLOW_STOP_UNITS (the doors'
systemd units, space-separated, "caddy"), PUBFLOW_NET_CARDS (the cards to count, space-separated; unset, every one but
loopback. On a machine whose other services talk among themselves on bridges of their own, name its card to the internet),
PUBFLOW_COUNT ("both", the default; "out": only what the cards sent, for a provider that bills only what goes out, as
Google Cloud does).
"""
import json
import os
import subprocess
from datetime import datetime, timezone

NET_DEV = os.environ.get("PUBFLOW_NET_DEV", "/proc/net/dev")
BOOT_ID = os.environ.get("PUBFLOW_BOOT_ID", "/proc/sys/kernel/random/boot_id")
OUT = os.environ.get("PUBFLOW_TRAFFIC_FILE", "/run/pubflow-traffic.json")
STATE = os.environ.get("PUBFLOW_TRAFFIC_STATE", "/var/lib/pubflow-traffic/state.json")
ALLOWANCE = float(os.environ["PUBFLOW_ALLOWANCE_GB"]) * 1e9
SINCE = datetime.fromisoformat(os.environ["PUBFLOW_SINCE"].replace("Z", "+00:00"))
STOP_AT = float(os.environ.get("PUBFLOW_STOP_AT") or 0.98)
UNITS = (os.environ.get("PUBFLOW_STOP_UNITS") or "caddy").split()
CARDS = (os.environ.get("PUBFLOW_NET_CARDS") or "").split()
OUT_ONLY = os.environ.get("PUBFLOW_COUNT") == "out"


def utc(s):
    return datetime.fromisoformat(s.replace("Z", "+00:00")) if s else datetime.now(timezone.utc)


def card_bytes():
    """Received and sent (or only sent) since boot on the cards counted."""
    total = 0
    with open(NET_DEV) as f:
        for line in f.readlines()[2:]:
            name, _, fields = line.partition(":")
            if name.strip() in CARDS if CARDS else name.strip() != "lo":
                v = fields.split()
                total += (0 if OUT_ONLY else int(v[0])) + int(v[8])
    return total


def allowance(t):
    start = datetime(t.year, t.month, 1, tzinfo=timezone.utc)
    end = datetime(t.year + t.month // 12, t.month % 12 + 1, 1, tzinfo=timezone.utc)
    if start <= SINCE < end:
        return ALLOWANCE * (end - SINCE).total_seconds() / (end - start).total_seconds()
    return ALLOWANCE


def write(path, value):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path + ".tmp", "w") as f:
        json.dump(value, f)
    os.chmod(path + ".tmp", 0o644)
    os.replace(path + ".tmp", path)


def main():
    t = utc(os.environ.get("PUBFLOW_GUARD_NOW"))
    month = t.strftime("%Y-%m")
    total = card_bytes()
    with open(BOOT_ID) as f:
        boot = f.read().strip()
    try:
        with open(STATE) as f:
            st = json.load(f)
    except (OSError, ValueError):
        st = {}
    # Counters start again at a reboot: then everything on them is new.
    since_last = total - st["last"] if st.get("boot") == boot and total >= st.get("last", 0) else total
    stopped = st.get("stopped", False)
    used = (st.get("used", 0) if st.get("month") == month else 0) + since_last
    limit = allowance(t)
    if used >= STOP_AT * limit:
        if not stopped or any(subprocess.run(["systemctl", "is-active", "--quiet", u]).returncode == 0 for u in UNITS):
            subprocess.run(["systemctl", "stop", *UNITS], check=True)
        stopped = True
    elif stopped:
        subprocess.run(["systemctl", "start", *UNITS], check=True)
        stopped = False
    write(STATE, {"month": month, "boot": boot, "last": total, "used": used, "stopped": stopped})
    write(OUT, {"month": month, "used": used, "allowance": limit, "stopped": stopped})
    print(f"{month}: {used / 1e9:.3f} of {limit / 1e9:.1f} GB" + (" (stopped: " + " ".join(UNITS) + ")" if stopped else ""))


if __name__ == "__main__":
    main()
