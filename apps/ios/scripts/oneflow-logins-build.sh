#!/bin/zsh
# The login import tool the Mac 发布机 uses to find and copy the web logins already on this Mac (ops/mac-publisher/logins,
# a command-line program because SweetCookieKit does not build under Mac Catalyst). Built once per version of its sources
# into ~/Projects/.deps/oneflow-logins/<hash>/ (outside the repo, both Mac architectures in one file); the Mac Catalyst build
# copies it into OneFlow.app/Contents/MacOS/oneflow-logins next to agent-browser (project.yml, 「Bundle agent-browser」).
# Prints the binary's path.
set -euo pipefail
PKG=${0:A:h}/../../../ops/mac-publisher/logins
PKG=${PKG:A}
HASH=$(cat "$PKG/Package.swift" "$PKG/Package.resolved" "$PKG"/Sources/**/*.swift | shasum | cut -c1-12)
DEST=${ONEFLOW_LOGINS_DIR:-$HOME/Projects/.deps/oneflow-logins}/$HASH
if [[ -x $DEST/oneflow-logins ]]; then echo "$DEST/oneflow-logins"; exit 0; fi
SCRATCH=$(mktemp -d)
trap 'rm -rf "$SCRATCH"' EXIT
# Out of Xcode's build settings (an iOS/Catalyst SDKROOT and deployment target would leak into SwiftPM).
build() {
  /usr/bin/env -i HOME="$HOME" PATH=/usr/bin:/bin:/usr/sbin:/sbin ${DEVELOPER_DIR:+DEVELOPER_DIR=$DEVELOPER_DIR} \
    swift build -c release --arch arm64 --arch x86_64 --package-path "$PKG" --scratch-path "$SCRATCH" "$@"
}
build >&2
mkdir -p "$DEST"
cp "$(build --show-bin-path)/oneflow-logins" "$DEST/oneflow-logins.part"
chmod 755 "$DEST/oneflow-logins.part"
mv "$DEST/oneflow-logins.part" "$DEST/oneflow-logins"
echo "$DEST/oneflow-logins"
