#!/usr/bin/env bash
set -euo pipefail

vendor="$(cd "$(dirname "$0")/../Vendor/Poki" && pwd)"
# Use the device's pairing port, pass links on launch, and capture the photo picker's thumbnails.
patch_files=("$vendor/remote-pairing-port.patch" "$vendor/launch-payload-url.patch" "$vendor/screenshot-preview.patch")
POKI_DIR="${POKI_DIR:-$HOME/Projects/.deps/poki-native}"
POKI_REPO="https://github.com/JosssphZhou/poki.git"
# The last Poki commit with Native services (added in 91fbb486, taken out again in e5071ac5).
POKI_COMMIT="aad24605237f0f4a39c6d572addb413c5774de2d"

if [ ! -e "$POKI_DIR/.git" ]; then
  echo "Poki is not in $POKI_DIR: cloning $POKI_REPO"
  mkdir -p "$(dirname "$POKI_DIR")"
  git clone "$POKI_REPO" "$POKI_DIR"
fi

head="$(git -C "$POKI_DIR" rev-parse HEAD)"
want="$(git -C "$POKI_DIR" rev-parse --verify --quiet "$POKI_COMMIT^{commit}" || true)"
if [ -z "$want" ]; then
  git -C "$POKI_DIR" fetch -q origin
  want="$(git -C "$POKI_DIR" rev-parse --verify "$POKI_COMMIT^{commit}")"
fi
if [ "$head" != "$want" ]; then
  if [ -n "$(git -C "$POKI_DIR" status --porcelain --untracked-files=no)" ]; then
    echo "$POKI_DIR is at ${head:0:8} with local changes, not at $POKI_COMMIT; it was left unchanged." >&2
    exit 1
  fi
  echo "Poki in $POKI_DIR is at ${head:0:8}: checking out $POKI_COMMIT"
  git -C "$POKI_DIR" checkout -q --detach "$want"
fi
echo "Poki is at $POKI_COMMIT in $POKI_DIR"

export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
# OneFlow's deployment target (project.yml): without it the C parts (aws-lc and others) are built for the SDK's own
# version, and an iPhone on an older iOS might refuse to start the app.
export IPHONEOS_DEPLOYMENT_TARGET="${IPHONEOS_DEPLOYMENT_TARGET:-26.1}"
if command -v brew >/dev/null 2>&1 && rustup_prefix="$(brew --prefix rustup 2>/dev/null)" && [ -d "$rustup_prefix/bin" ]; then
  export PATH="$rustup_prefix/bin:$PATH"
fi

"$POKI_DIR/native/launcher/fetch-idevice.sh"

# Build the small launcher in a temporary checkout. Other consumers keep their upstream sources and archive.
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
git -C "$POKI_DIR" archive "$want" native/launcher native/bridge | tar -x -C "$stage"
ln -s "$POKI_DIR/.deps" "$stage/.deps"
ln -s "$POKI_DIR/desktop" "$stage/desktop"
cd "$stage"
for patch_file in "${patch_files[@]}"; do git apply "$patch_file"; done
cd native/launcher
export CARGO_TARGET_DIR="$POKI_DIR/native/launcher/target"
for target in aarch64-apple-ios aarch64-apple-ios-sim; do
  cargo build --locked --lib --release --target "$target"
  ls -l "$CARGO_TARGET_DIR/$target/release/liboneflow_poki_launcher.a"
done
