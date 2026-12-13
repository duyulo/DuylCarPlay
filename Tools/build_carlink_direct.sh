#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
work="$root/.local/carlink-direct"
upstream="$work/upstream"
revision=5bedbd0713d6262c6f58cdbb75e31c2aaca2b598
manifest="$root/Native/CarLinkDirect/Cargo.toml"

if [[ ! -f "$upstream/rust/oxp-clink/Cargo.toml" ]]; then
    mkdir -p "$upstream"
    git -C "$upstream" init -q
    git -C "$upstream" fetch -q --depth=1 https://github.com/OpenXPlay/OpenXPlay-Stream.git "$revision"
    git -C "$upstream" checkout -q --detach FETCH_HEAD
fi
[[ "$(git -C "$upstream" rev-parse HEAD)" == "$revision" ]]

# The upstream raw TCP connector supplies sockaddr_in.sin_len on macOS.
# iOS uses the same Darwin socket layout.
python3 - "$upstream/rust/oxp-clink/src/bound_socket.rs" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
source = path.read_text()
original = '#[cfg(target_os = "macos")]'
patched = '#[cfg(target_vendor = "apple")]'
if original in source:
    assert source.count(original) == 1
    path.write_text(source.replace(original, patched))
else:
    assert patched in source
PY

export CARGO_TARGET_DIR="$work/target"
cargo build --locked --release --manifest-path "$manifest" --target aarch64-apple-ios
cat > "$work/output.xcconfig.tmp" <<'EOF'
CARLINK_DIRECT_SWIFT_FLAGS[sdk=iphoneos*] = CARLINK_DIRECT
CARLINK_DIRECT_LINK_FLAGS[sdk=iphoneos*] = "$(SRCROOT)/.local/carlink-direct/target/aarch64-apple-ios/release/libcarwithin_carlink.a" -lresolv -liconv -framework Security -framework SystemConfiguration
EOF
mv "$work/output.xcconfig.tmp" "$work/output.xcconfig"
