#!/bin/bash
set -euo pipefail
project_root="$(cd "$(dirname "$0")/.." && pwd)"
work_dir="$(mktemp -d /private/tmp/carwithin-kove-media.XXXXXX)"
trap 'rm -rf "$work_dir"' EXIT
swiftc -swift-version 5 \
  "$project_root"/Sources/TDSCarKitCore/{Binary,VideoCodec,AnnexB,Localization}.swift \
  "$project_root"/App/{TailingSocket,TailingProtocol,TailingDisplayProfile,Zeeho62MediaSize,TailingH264Decoder,TailingIdentity}.swift \
  "$project_root"/App/{EryaProtocol,EryaConnection,Kove450RRProtocol,Kove450RRConnection,Kove450RRRecovery,KoveVideoSourceLease}.swift \
  "$project_root"/App/{YunmoProtocol,YunmoConnection,ThinkerRideProtocol,ThinkerRideConnection,ShouquProtocol,ShouquConnection}.swift \
  "$project_root"/App/{NinebotProtocol,NinebotH264Encoder,MotorcycleProfile,MotorcycleOutput}.swift \
  "$project_root"/Tools/{Kove450RRTestVideo,Kove450RRMediaSmoke,Kove450RRRecoverySmoke}.swift -o "$work_dir/kove-media-test"
"$work_dir/kove-media-test" "$@"
