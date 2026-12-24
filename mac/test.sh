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
xcrun swiftc -swift-version 5 -target arm64-apple-macosx15.0 -module-cache-path "$out/swift-cache" \
 -import-objc-header Sources/SwipeBridge.h Shared/*.swift Sources/{Trace,LiveWire,ProductWire}.swift \
 Tests/ProductWireTest.swift "$out/BridgeTest.o" -o "$out/ProductWireTest"
xcrun swiftc -swift-version 5 -target arm64-apple-macosx15.0 -module-cache-path "$out/swift-cache" \
 Sources/TargetFocus.swift Tests/TargetFocusTest.swift -o "$out/TargetFocusTest"
cd ..
"$out/ProductWireTest"
"$out/TargetFocusTest"
"$out/MeshLaunchTest"
"$out/RelayVideoTest"
"$out/VideoWireOrderTest"
"$out/PointerDriverTest"
"$out/ProbeTests"
"$out/TouchLabTests" "$@"

# Hardware encoder + synthetic scrolling text, loopback UDP only.
if [[ "${TOUCHLAB_TEST_SWIPE_VIDEO:-0}" == 1 ]]; then
  xcrun swiftc -O -swift-version 5 -target arm64-apple-macosx15.0 -module-cache-path "$out/swift-cache" \
    -import-objc-header mac/Sources/SwipeBridge.h mac/Sources/{Trace,LiveSocket,DeskCapture,VideoWire,VideoSender}.swift \
    mac/Tests/SwipeVideoTest.swift "$out/BridgeTest.o" -o "$out/SwipeVideoTest"
  "$out/SwipeVideoTest"
fi

# AppKit needs a logged-in WindowServer even though no window is ever shown.
if [[ "${TOUCHLAB_TEST_DRAG:-0}" == 1 ]]; then
  xcrun swiftc -swift-version 5 -target arm64-apple-macosx15.0 -module-cache-path "$out/swift-cache" \
    -import-objc-header mac/Sources/SwipeBridge.h -D OFFSCREEN mac/Shared/*.swift mac/Sources/*.swift \
    mac/Tests/InterfaceCheck.swift "$out/BridgeTest.o" -o "$out/InterfaceCheck"
  "$out/InterfaceCheck" "$out/DragPreview.png" --drag
  "$out/InterfaceCheck" "$out/DragPreviewSecondary.png" --drag --secondary
fi

if [[ "${TOUCHLAB_TEST_FOCUS_NATIVE:-0}" == 1 ]]; then
  xcrun swiftc -swift-version 5 -target arm64-apple-macosx15.0 -module-cache-path "$out/swift-cache" \
    mac/Sources/TargetFocus.swift mac/Tests/TargetFocusNativeTest.swift -o "$out/TargetFocusNativeTest"
  "$out/TargetFocusNativeTest"
fi

if [[ "${TOUCHLAB_TEST_HOST_WINDOW:-0}" == 1 ]]; then
  xcrun swiftc -swift-version 5 -target arm64-apple-macosx15.0 -module-cache-path "$out/swift-cache" \
    mac/Sources/HostLifetime.swift mac/Tests/HostLifetimeTest.swift -o "$out/HostLifetimeTest"
  marker="$("$out/HostLifetimeTest")"
  [[ "$marker" == "PASS   授权后隐藏唯一窗口，保持进程并可重新打开" ]]
  printf '%s\n' "$marker"
fi
