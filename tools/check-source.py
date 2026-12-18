import argparse
import hashlib
from pathlib import Path
import re
import subprocess
import sys

root = Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser(description="Offline scan of files, commit metadata and reachable Git objects")
parser.add_argument("--initial", action="store_true", help="require one clean root commit and no remotes")
args = parser.parse_args()
issues = set()
checked = set()
media = set()
objects = 0

def git(*arguments):
    return subprocess.check_output(["git", "-C", root, *arguments])

def digest(data):
    return hashlib.sha256(data).hexdigest()

approved = {}
for record in (root / "tools/icons.sha256").read_text().splitlines():
    checksum, path = record.split("  ", 1)
    approved.setdefault(path, set()).add(checksum)  # a path's earlier reviewed versions stay in history

allowed_blobs = {
    "f4aef30b1f0fca8666c0699c53c77074645925edfd70b5250bbb3ce851892c59",
    "4698a8b080142479c2f14fda75c7270a625babb6f195b4e1dfc1a82610a6d5b8",
    "e749e4ab1a50184ea0d560816d0d0d97a267c61571ba624c271e7462a5ce067b",
    "35c45c8aa00990d0d277b0b7d7fcda0fa1e7c6c825e2d8a6fdaa9f9c27767491",
}
public_hosts = set("""
apple.com apache.org fsf.org gnu.org github.com githubusercontent.com gitlab.com w3.org
qq.com weixin.qq.com xiaohongshu.com bilibili.com douyin.com x.com openai.com
ns.adobe.com ns.google.com creativecommons.org example.com example.invalid example.test cloudflare.com
relay.invalid relay.test lan.local poki-relay.you.workers.dev
""".split())
special_ips = set("127.0.0.1 0.0.0.0 10.7.0.1 10.7.0.2 255.255.255.255 158.0.0.0".split())
test_ips = set("192.0.2.1 198.51.100.1 198.51.100.2 10.0.0.5 10.255.255.1 169.254.3.4 172.20.1.1 172.32.1.1 192.168.1.2 192.168.1.20 192.168.1.300 8.8.8.8".split())
test_hosts = set("1password.com deadbeef.com mac.local mac-mini.local imac.local lan.local 0x0a.0.0.1".split())
blocked_path = re.compile(r"(?i)(?:^|/)(?:secrets?|\.env[^/]*|\.ssh|\.gitmodules|\.npmrc|\.netrc|credentials|handoff\.md|(?:mika|relay|tokens|model-endpoint|auth)\.json)(?:/|$)|\.(?:pem|key|p8|p12|token|mobileprovision|provisionprofile|ipa|jpe?g|heic|webp|gif|mp4|mov|pdf|zip|log|sqlite3?|db|wav|m4a)$")
rules = {
    "private key": r"-----BEGIN (?:[A-Z0-9 ]+ )?PRIVATE KEY-----",
    "provider key": r"\b(?:AKIA[A-Z0-9]{16}|AIza[\w-]{32,}|sk-[\w-]{20,}|gh[pousr]_[\w-]{26,}|github_pat_[\w-]{26,}|xox[baprs]-[\w-]{12,}|pfd_[\w-]{24,})",
    "bearer or JWT": r"(?i)\bbearer\s+[\w.+/=-]{16,}|\beyJ[\w-]{10,}\.[\w-]{10,}\.[\w-]{6,}",
    "credential": r'''(?i)\b[\w-]*(?:token|secret|passw(?:or)?d|api_?key|access_?key|private_?key|auth_token|web_session|sessionid|sid_tt|sid_guard|pass_ticket|slave_sid)["']?\s*[:=]\s*["']?[\w+/=-]{16,}(?=["'\s,;]|$)''',
    "URL credentials": r"(?i)\b(?:https?|ssh)://[^/\s]+:[^/\s]+@",
    "device or signing identity": r"(?i)\b0000\d{4}-[0-9a-f]{16}\b|(?:development_team|teamid|team_id|teamidentifier)\W{1,8}[A-Z0-9]{10}\b",
    "local path or tunnel": r"(?i)(?<!\\)/(?:Users|home)/[\w.-]+|[\w-]+\.(?:trycloudflare\.com|(?:tail\w+\.)?ts\.net)\b",
    "phone": r"(?<![\w.])1[3-9]\d{9}(?![\w.])",
    "street address": r"[\u4e00-\u9fff]{2,}(?:路|街|巷|弄|大道)\s*\d{1,5}\s*(?:弄|号)|[\u4e00-\u9fff]{2,}市[\u4e00-\u9fff]{1,6}区[\u4e00-\u9fff]{2,}(?:街道|路|小区|大道)",
}
patterns = {kind: re.compile(pattern) for kind, pattern in rules.items()}

def inspect(path, data):
    checksum = digest(data)
    if (path, checksum) in checked:
        return
    checked.add((path, checksum))
    if blocked_path.search(path):
        issues.add((path, "sensitive filename"))
    if path.lower().endswith((".png", ".svg")):
        if checksum not in approved.get(path, ()):
            issues.add((path, "unreviewed image"))
        media.add(path)
        return
    try:
        text = path + "\n" + data.decode("utf-8")
        if "\0" in text:
            issues.add((path, "binary content"))
    except UnicodeDecodeError:
        issues.add((path, "binary content"))
        return
    for kind, pattern in patterns.items():
        if pattern.search(text):
            issues.add((path, kind))
    for email in re.findall(r"[\w.%+-]+@[\w.-]+\.[A-Za-z]{2,}\b", text, re.ASCII):
        if email != "contributors@example.invalid" and checksum != "728536b4160e051f86d7c9c388f704866b3d512cd7df97ac3516c65279523c4e":
            issues.add((path, "email"))
    test = "Tests/" in path or path.startswith("ops/tests/") or path == "tools/check-source.py"
    for host in re.findall(r"(?i)\b(?:https?|wss?|ssh)://([a-z0-9-]+(?:\.[a-z0-9-]+)+)", text):
        host = host.lower()
        if all(part.isdigit() for part in host.split(".")) or (test and host in test_hosts):
            continue
        if not any(host == suffix or host.endswith("." + suffix) for suffix in public_hosts):
            issues.add((path, "unreviewed URL host"))
    for address in re.findall(r"(?<![\d.])(?:\d{1,3}\.){3}\d{1,3}(?![\d.])", text):
        documentation = address.startswith(("192.0.2.", "198.51.100.", "203.0.113."))  # RFC 5737
        if address not in special_ips and not documentation and not (test and address in test_ips):
            issues.add((path, "unreviewed IPv4"))
    for value in re.findall(rb"[a-zA-Z0-9+/_-]{80,}={0,2}", data):
        if digest(value) not in allowed_blobs:
            issues.add((path, "long encoded value"))

files = 0
for item in root.rglob("*"):
    relative = item.relative_to(root)
    if relative.parts[0] == ".git":
        continue
    if item.is_symlink():
        issues.add((str(relative), "symlink"))
    elif item.is_file():
        files += 1
        inspect(str(relative), item.read_bytes())

if (root / ".git").exists():
    if args.initial:
        if git("remote").strip() or git("for-each-ref", "--format=%(refname)").splitlines() != [b"refs/heads/main"]:
            issues.add(("git", "unexpected remote or reference"))
        if git("rev-list", "--count", "--all").strip() != b"1" or git("rev-list", "--parents", "-1", "HEAD").count(b" "):
            issues.add(("git", "not a single root commit"))
        if git("status", "--porcelain", "--ignored", "--untracked-files=all"):
            issues.add(("git", "changed, ignored or untracked files"))
        if git("fsck", "--full", "--no-reflogs", "--unreachable").strip():
            issues.add(("git", "unreachable objects"))
    names = git("rev-list", "--objects", "--all").splitlines()
    contents = subprocess.run(["git", "-C", root, "cat-file", "--batch"], input=b"".join(line.split(b" ", 1)[0] + b"\n" for line in names), stdout=subprocess.PIPE, check=True).stdout
    offset = 0
    for line in names:
        end = contents.index(b"\n", offset)
        oid, kind, size = contents[offset:end].split()
        offset = end + 1 + int(size)
        if kind != b"tree":
            name = line.partition(b" ")[2].decode() or kind.decode()
            inspect(name, contents[end + 1:offset])
            objects += 1
        offset += 1
elif args.initial:
    issues.add(("git", "missing repository"))

for path, issue in sorted(issues):
    print(f"FAIL {issue} in {path}", file=sys.stderr)
print(f"files={files} git_content_objects={objects} checked_icons={len(media)} findings={len(issues)}")
sys.exit(bool(issues))
