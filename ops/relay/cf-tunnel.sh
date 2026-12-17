#!/bin/bash
# An official relay's door: a Cloudflare tunnel that RELAY_HOST goes through to the relay on the machine
# (README「从零搭一台对外的中转」). It uses the Cloudflare login `cloudflared tunnel login` leaves in ~/.cloudflared/cert.pem, on this
# computer or on CF_SSH (an ssh host that has it); that login never leaves its machine. Only the tunnel's own run credentials come
# back, to ~/.cache/oneflow-tunnel/<tunnel name>.json (600), next to old-dns.json. Neither goes into the repo.
#   status           the tunnel, its connections, and what the host resolves to
#   create           make the tunnel (refuses if one by that name exists)
#   push <ssh-host>  put the tunnel's config and credentials on the machine, install and (re)start oneflow-tunnel.service;
#                    the tunnel hands requests to the relay on 127.0.0.1:RELAY_PORT
#   route            point the host at the tunnel (orange-cloud CNAME); what it pointed at before goes into old-dns.json
#   rollback         put back what old-dns.json holds
# env: RELAY_HOST (your domain, required), TUNNEL_NAME (oneflow-relay), RELAY_PORT (8091), CF_SSH (unset: this computer)
set -u
NAME=${TUNNEL_NAME:-oneflow-relay}; HOST=${RELAY_HOST:?set RELAY_HOST to your domain}
L="$HOME/.cache/oneflow-tunnel"; C="$L/$NAME.json"; HERE=$(cd "$(dirname "$0")" && pwd)
mkdir -p "$L"; chmod 700 "$L"

if [ "${1:-}" = push ]; then
  [ -n "${2:-}" ] && [ -s "$C" ] || { echo "push <ssh-host>, after create (needs $C)"; exit 1; }
  id=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["TunnelID"])' "$C")
  D=/etc/cloudflared-oneflow
  ssh "$2" "sudo install -d -m 700 $D && sudo sh -c 'umask 077; cat > $D/$id.json'" < "$C" &&
  printf 'tunnel: %s\ncredentials-file: %s/%s.json\ningress:\n  - hostname: %s\n    service: http://127.0.0.1:%s\n  - service: http_status:404\n' \
    "$id" "$D" "$id" "$HOST" "${RELAY_PORT:-8091}" | ssh "$2" "sudo sh -c 'cat > $D/config.yml'" &&
  # cloudflared is in /usr/bin from the apt source, in /usr/local/bin when installed by hand.
  ssh "$2" "sudo sh -c 'sed \"s|/usr/bin/cloudflared|\$(command -v cloudflared)|\" > /etc/systemd/system/oneflow-tunnel.service'" < "$HERE/oneflow-tunnel.service" &&
  ssh "$2" "sudo systemctl daemon-reload && sudo systemctl enable -q oneflow-tunnel && sudo systemctl restart oneflow-tunnel && systemctl is-active oneflow-tunnel"
  exit
fi

old=$( [ -s "$L/old-dns.json" ] && base64 < "$L/old-dns.json" | tr -d '\n' || printf '[]' | base64)
py() { if [ -n "${CF_SSH:-}" ]; then ssh -o BatchMode=yes -o ConnectTimeout=15 "$CF_SSH" python3 - "$@"; else python3 - "$@"; fi; }
out=$(py "${1:-status}" "$NAME" "$HOST" "$old" <<'PY'
import base64, json, os, re, secrets, sys, urllib.request, urllib.error
op, name, host, old = sys.argv[1], sys.argv[2], sys.argv[3], json.loads(base64.b64decode(sys.argv[4]))
t = open(os.path.expanduser("~/.cloudflared/cert.pem")).read()
d = json.loads(base64.b64decode("".join(re.search(r"TOKEN-----(.*?)-----END", t, re.S).group(1).split())))
acc, zone = d["accountID"], d["zoneID"]
def api(method, path, body=None):
    req = urllib.request.Request("https://api.cloudflare.com/client/v4" + path, method=method,
        data=None if body is None else json.dumps(body).encode(),
        headers={"Authorization": "Bearer " + d["apiToken"], "Content-Type": "application/json"})
    try:
        return json.load(urllib.request.urlopen(req, timeout=30))
    except urllib.error.HTTPError as e:
        return json.load(e)
def must(r, what):
    if not r.get("success"):
        sys.exit(f"{what} 失败: {r.get('errors')}")
    return r["result"]
tun = [x for x in must(api("GET", f"/accounts/{acc}/cfd_tunnel?is_deleted=false&name={name}"), "查隧道") if x["name"] == name]
rec = must(api("GET", f"/zones/{zone}/dns_records?name={host}"), "查解析")
keep = ("type", "name", "content", "proxied", "ttl", "comment")
if op == "status":
    print(json.dumps({"tunnels": [(x["id"], x["status"], len(x.get("connections") or [])) for x in tun],
                      "dns": [(x["name"], x["type"], x["content"], x["proxied"]) for x in rec]}))
elif op == "create":
    if tun:
        sys.exit(f"隧道已存在：{[x['id'] for x in tun]}（它的凭据在 ~/.cache/oneflow-tunnel/ 就直接 push；没了就换个 TUNNEL_NAME 新建）")
    secret = base64.b64encode(secrets.token_bytes(32)).decode()
    t = must(api("POST", f"/accounts/{acc}/cfd_tunnel", {"name": name, "tunnel_secret": secret, "config_src": "local"}), "建隧道")
    print(json.dumps({"AccountTag": acc, "TunnelSecret": secret, "TunnelID": t["id"]}))
elif op == "route":
    if len(tun) != 1:
        sys.exit("先 create")
    target = tun[0]["id"] + ".cfargotunnel.com"
    if any(x["type"] == "CNAME" and x["content"] == target for x in rec):
        print(json.dumps({"already": True})); sys.exit()
    saved = [{k: x.get(k) for k in keep} for x in rec]
    for x in rec:
        must(api("DELETE", f"/zones/{zone}/dns_records/{x['id']}"), "删旧解析")
    must(api("POST", f"/zones/{zone}/dns_records", {"type": "CNAME", "name": host, "content": target, "proxied": True, "ttl": 1,
         "comment": f"OneFlow official relay via tunnel {name}"}), "建解析")
    print(json.dumps({"old": saved}))
elif op == "rollback":
    if not old:
        sys.exit("没有 old-dns.json")
    for x in rec:
        must(api("DELETE", f"/zones/{zone}/dns_records/{x['id']}"), "删解析")
    for x in old:
        must(api("POST", f"/zones/{zone}/dns_records", {k: v for k, v in x.items() if v is not None}), "建回旧解析")
    print(json.dumps({"restored": len(old)}))
else:
    sys.exit("status | create | push <ssh-host> | route | rollback")
PY
) || { echo "$out"; exit 1; }
case "${1:-status}" in
create) (umask 077; echo "$out" > "$C"); python3 -c 'import json,sys;print("tunnel="+json.load(open(sys.argv[1]))["TunnelID"])' "$C";;
route) python3 -c 'import json,sys;d=json.loads(sys.argv[1]);json.dump(d.get("old",[]),open(sys.argv[2],"w"),indent=1) if "old" in d else None;print(sys.argv[1])' "$out" "$L/old-dns.json";;
*) echo "$out";;
esac
