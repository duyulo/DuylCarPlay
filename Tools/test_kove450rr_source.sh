#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d /private/tmp/carwithin-kove-source.XXXXXX)"
trap 'rm -rf "$work"' EXIT
xcrun clang -c "$root/Sources/CTDSCarKitCrypto/TDSCarKitCrypto.c" \
  -I "$root/Sources/CTDSCarKitCrypto/include" -o "$work/core.o"
xcrun clang -c "$root/Sources/CTDSCarKitCrypto/DLSecp256k1.c" \
  -I "$root/Sources/CTDSCarKitCrypto/include" -o "$work/dl.o"
xcrun swiftc -swift-version 5 -parse-as-library \
  -import-objc-header "$root/Sources/CTDSCarKitCrypto/include/TDSCarKitCrypto.h" \
  "$root"/Sources/TDSCarKitCore/*.swift "$root"/Sources/TDSCarKitCore/Vendor/BigInt/*.swift \
  "$root"/App/{MediaSockets,CarPlayAudio,CarPlayMediaSession,KoveVideoSourceLease}.swift \
  "$root"/App/{TailingSocket,TailingProtocol,TailingDisplayProfile,Zeeho62MediaSize}.swift \
  "$root"/App/{NinebotProtocol,NinebotH264Encoder,TailingH264Decoder}.swift \
  "$root"/Tools/{Kove450RRTestVideo,Kove450RRSourceSmoke}.swift "$work/core.o" "$work/dl.o" -o "$work/source-test"
"$work/source-test"
