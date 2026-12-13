#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/carwithin-easyconn-wire.XXXXXX")"
cleanup() {
  sudo ifconfig lo0 -alias 198.18.0.1 >/dev/null 2>&1 || true
  sudo ifconfig lo0 -alias 198.18.0.2 >/dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT
# The production engine intentionally excludes 127/8 and same-host instrument addresses.
# Two local benchmark-network aliases model distinct phone and dash peers without changing that guard.
sudo ifconfig lo0 alias 198.18.0.1 255.255.255.0
sudo ifconfig lo0 alias 198.18.0.2 255.255.255.0
swift build --package-path "$root/Vendor/OpenCfMotoKit"
bin="$(swift build --package-path "$root/Vendor/OpenCfMotoKit" --show-bin-path)"
swiftc -swift-version 5 -I "$bin/Modules" \
  "$bin"/OpenCfMotoCore.build/*.o \
  "$root/Sources/TDSCarKitCore/Localization.swift" \
  "$root/Sources/TDSCarKitCore/Binary.swift" \
  "$root/App/TailingProtocol.swift" "$root/App/TailingDisplayProfile.swift" \
  "$root/App/TailingSocket.swift" "$root/App/EasyConnHuidSigner.swift" \
  "$root/App/EasyConnLegacyBridge.swift" "$root/Tools/EasyConnBridgeSmoke.swift" -o "$work/wire-test"
"$work/wire-test"
