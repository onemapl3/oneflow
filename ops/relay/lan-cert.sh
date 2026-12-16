#!/bin/bash
set -euo pipefail

if [ "$#" -ne 1 ] || [ -z "$1" ]; then
  echo "用法：lan-cert.sh <证书目录>" >&2
  exit 2
fi
umask 077
mkdir -p -- "$1"
cd -- "$1"
have=0
for file in lan.crt lan.key; do
  if [ -e "$file" ] || [ -L "$file" ]; then have=$((have + 1)); fi
done
if [ "$have" -eq 2 ]; then
  echo "lan.crt 和 lan.key 已存在" >&2
  exit 1
elif [ "$have" -eq 1 ]; then
  echo "只有 lan.crt、lan.key 其中一个：上次没生成完。确认没在用后删掉它，再运行" >&2
  exit 1
fi
chmod 700 .
tmp=$(mktemp -d .lan-cert.XXXXXXXX)
cleanup() {
  # Undo a partial install only if the published key is still our own.
  if [[ lan.key -ef "$tmp/lan.key" && ! lan.crt -ef "$tmp/lan.crt" ]]; then
    rm -f lan.key
  fi
  rm -rf -- "$tmp"
}
trap cleanup EXIT
host=$(/usr/sbin/scutil --get LocalHostName)
cat > "$tmp/openssl.cnf" <<EOF
[req]
prompt = no
distinguished_name = subject
[subject]
CN = $host
[server]
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature
extendedKeyUsage = serverAuth
subjectAltName = DNS:$host.local
EOF
/usr/bin/openssl ecparam -name prime256v1 -param_enc named_curve -genkey -noout -out "$tmp/lan.key"
/usr/bin/openssl req -new -x509 -sha256 -days 3650 -key "$tmp/lan.key" \
  -config "$tmp/openssl.cnf" -extensions server -out "$tmp/lan.crt"
# The hard links publish complete files and fail if another invocation won the race.
ln "$tmp/lan.key" lan.key
ln "$tmp/lan.crt" lan.crt
/usr/bin/openssl x509 -in lan.crt -outform DER | /usr/bin/openssl dgst -sha256 -binary | \
  /usr/bin/openssl base64 -A | tr '+/' '-_' | tr -d '='
echo
