#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
build="$PWD/.build/product/loop"
mkdir -p "$build"
jdk="$PWD/.build/android/jdk/Contents/Home/bin"
"$jdk/javac" --release 8 -encoding UTF-8 -d "$build" \
    android/app/src/main/java/dev/leo/touchlab/{LiveWire,SessionCipher,LiveClient,LiveMotion,GestureEngine,FullscreenChecks,VideoClient,VideoWire,VideoReorder,AvcFrame,DirectTouch}.java \
    android/app/src/test/java/dev/leo/touchlab/ProductProbe.java
xcrun clang -O2 -mmacosx-version-min=15 -c mac/Sources/SwipeBridge.c -o "$build/bridge.o"
xcrun swiftc -swift-version 5 -target arm64-apple-macosx15.0 -module-cache-path .build/mac/swift-cache \
    -import-objc-header mac/Sources/SwipeBridge.h \
    mac/Shared/*.swift mac/Sources/{LiveWire,Trace,LiveSocket,ProductWire,ProductLAN}.swift \
    mac/Tests/ProductLoop.swift "$build/bridge.o" -o "$build/test"
"$build/test" "$jdk/java" "$build"
