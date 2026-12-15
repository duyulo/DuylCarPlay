#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/carwithin-first-video.XXXXXX")"
trap 'rm -rf "$test_dir"' EXIT
xcrun clang -c Sources/CTDSCarKitCrypto/TDSCarKitCrypto.c -I Sources/CTDSCarKitCrypto/include -o "$test_dir/crypto.o"
xcrun clang -c Sources/CTDSCarKitCrypto/DLSecp256k1.c -I Sources/CTDSCarKitCrypto/include -o "$test_dir/dl.o"
xcrun swiftc -swift-version 5 -import-objc-header Sources/CTDSCarKitCrypto/include/TDSCarKitCrypto.h \
  Sources/TDSCarKitCore/*.swift Sources/TDSCarKitCore/Vendor/BigInt/*.swift \
  App/{CarPlayAudio,CarPlayMediaSession,MediaSockets}.swift Tools/FirstVideoSmoke.swift \
  "$test_dir/crypto.o" "$test_dir/dl.o" -o "$test_dir/test"
"$test_dir/test"
