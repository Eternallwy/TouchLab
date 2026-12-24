#!/bin/bash
# Synthetic LAN/mesh preview only. No ScreenCaptureKit source or actual input.
set -euo pipefail
cd "$(dirname "$0")/../.."
case "${1:-}" in
    "") out="$PWD/.build/redmi-gesture"; cache="$PWD/.build/mac/swift-cache" ;;
    --mesh) out="$PWD/.build/mesh/device-host"; cache="$out/cache" ;;
    *) echo "用法  $0 [--mesh]" >&2; exit 2 ;;
esac
mkdir -p "$out" "$cache"
xcrun clang -O2 -mmacosx-version-min=15 -c mac/Sources/SwipeBridge.c -o "$out/bridge.o"
xcrun swiftc -O -D LOOPBACK_TEST -D VIDEO_TEST -D DEVICE_TEST \
    -swift-version 5 -target arm64-apple-macosx15.0 -module-cache-path "$cache" \
    -import-objc-header mac/Sources/SwipeBridge.h \
    mac/Shared/*.swift mac/Sources/{Trace,Inputs,Session,Diagnostics,ProductLAN,ProductSession,ProductWire,PairingServiceClient,TargetFocus,LiveReceiver,LiveMesh,LiveSocket,LiveWire,PointerDriver,PointerStream,VideoShare,VideoSender,VideoWire}.swift \
    mac/Tests/DeviceProbe.swift "$out/bridge.o" -o "$out/device-probe"
xcrun swiftc -O -swift-version 5 -target arm64-apple-macosx15.0 -module-cache-path "$cache" \
    mac/Sources/DeskCapture.swift mac/Tests/DeskCaptureTest.swift -o "$out/generate"
tmp="$(mktemp -d "$out/clip.XXXXXXXX")"
trap 'rm -f "$tmp/synthetic.h264" "$tmp/relay.h264"; rmdir "$tmp"' EXIT
"$out/generate" --sample "$tmp/synthetic.h264"
mv "$tmp/synthetic.h264" "$out/synthetic.h264"
if [[ "${1:-}" == --mesh ]]; then
    "$out/generate" --sample-light "$tmp/relay.h264"
    mv "$tmp/relay.h264" "$out/relay.h264"
fi
