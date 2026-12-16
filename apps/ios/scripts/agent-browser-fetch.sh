#!/bin/zsh
# The web tool the Mac 发布机 drives its browsers with: agent-browser (Apache-2.0, one native binary, no Node needed to
# run it), pinned to one version, kept in ~/Projects/.deps/agent-browser/<version>/ (outside the repo). The Mac Catalyst
# build copies it into OneFlow.app/Contents/MacOS/agent-browser (project.yml, 「Bundle agent-browser」); the build runs this
# script itself when the binary is not there yet. Nothing is installed system-wide.
set -euo pipefail
VERSION=0.27.0
DEST=${AGENT_BROWSER_DIR:-$HOME/Projects/.deps/agent-browser/$VERSION}
if [[ -x $DEST/agent-browser && -f $DEST/LICENSE ]]; then echo "$DEST/agent-browser"; exit 0; fi
TMP=$(mktemp -d)
trap 'rm -f "$TMP"/*.tgz; rm -rf "$TMP/x"; rmdir "$TMP" 2>/dev/null || true' EXIT
(cd "$TMP" && npm pack --silent "agent-browser@$VERSION" >/dev/null)
mkdir -p "$TMP/x" "$DEST"
tar -xzf "$TMP"/agent-browser-$VERSION.tgz -C "$TMP/x" package/LICENSE package/bin/agent-browser-darwin-arm64 package/bin/agent-browser-darwin-x64
# One file for both Mac architectures.
lipo -create "$TMP/x/package/bin/agent-browser-darwin-arm64" "$TMP/x/package/bin/agent-browser-darwin-x64" -output "$DEST/agent-browser.part"
chmod 755 "$DEST/agent-browser.part"
"$DEST/agent-browser.part" --version >/dev/null
cp "$TMP/x/package/LICENSE" "$DEST/LICENSE"
mv "$DEST/agent-browser.part" "$DEST/agent-browser"
echo "$DEST/agent-browser"
