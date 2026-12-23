#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
out="$PWD/.build/mac"
mkdir -p "$out"
cd mac
xcrun clang -Wall -Wextra -Wno-unused-parameter -Werror -O2 -mmacosx-version-min=15 -c Sources/SwipeBridge.c -o "$out/BridgeTest.o"
xcrun swiftc -swift-version 5 -target arm64-apple-macosx15.0 -module-cache-path "$out/swift-cache" \
 -import-objc-header Sources/SwipeBridge.h Shared/*.swift Sources/{Trace,Inputs,Session,Diagnostics}.swift Tests/TestMain.swift "$out/BridgeTest.o" -o "$out/TouchLabTests"
xcrun swiftc -swift-version 5 -target arm64-apple-macosx15.0 -module-cache-path "$out/swift-cache" \
 Shared/*.swift Probes/{Support,Screen,Audio}.swift Tests/{ProbeTests,AudioChecks}.swift -o "$out/ProbeTests"
xcrun swiftc -swift-version 5 -target arm64-apple-macosx15.0 -module-cache-path "$out/swift-cache" \
 -import-objc-header Sources/SwipeBridge.h Shared/*.swift Sources/{Trace,LiveWire,PointerDriver,PointerStream}.swift \
 Tests/{PointerDriverTest,PointerStreamTests}.swift "$out/BridgeTest.o" -o "$out/PointerDriverTest"
xcrun swiftc -swift-version 5 -target arm64-apple-macosx15.0 -module-cache-path "$out/swift-cache" \
 Sources/VideoWire.swift Tests/VideoWireOrderTest.swift -o "$out/VideoWireOrderTest"
xcrun swiftc -swift-version 5 -target arm64-apple-macosx15.0 -module-cache-path "$out/swift-cache" \
 -import-objc-header Sources/SwipeBridge.h Sources/{Trace,LiveSocket,LiveMesh}.swift \
 Tests/MeshLaunchTest.swift "$out/BridgeTest.o" -o "$out/MeshLaunchTest"
xcrun swiftc -swift-version 5 -target arm64-apple-macosx15.0 -module-cache-path "$out/swift-cache" \
 -import-objc-header Sources/SwipeBridge.h Sources/{Trace,LiveSocket,VideoWire,VideoSender}.swift \
 Tests/RelayVideoTest.swift "$out/BridgeTest.o" -o "$out/RelayVideoTest"
cd ..
"$out/MeshLaunchTest"
"$out/RelayVideoTest"
"$out/VideoWireOrderTest"
"$out/PointerDriverTest"
"$out/ProbeTests"
"$out/TouchLabTests" "$@"

# AppKit needs a logged-in WindowServer even though no window is ever shown.
if [[ "${TOUCHLAB_TEST_DRAG:-0}" == 1 ]]; then
  xcrun swiftc -swift-version 5 -target arm64-apple-macosx15.0 -module-cache-path "$out/swift-cache" \
    -import-objc-header mac/Sources/SwipeBridge.h -D OFFSCREEN mac/Shared/*.swift mac/Sources/*.swift \
    mac/Tests/InterfaceCheck.swift "$out/BridgeTest.o" -o "$out/InterfaceCheck"
  "$out/InterfaceCheck" "$out/DragPreview.png" --drag
  "$out/InterfaceCheck" "$out/DragPreviewSecondary.png" --drag --secondary
fi
