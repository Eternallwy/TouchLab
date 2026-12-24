#!/bin/bash
# Reuse the verified local toolchain prepared by build.sh --prepare.
set -euo pipefail
cd "$(dirname "$0")/../.."
mkdir -p .build/mac
work="$(mktemp -d "$PWD/.build/live.XXXXXXXX")"
trap 'rm -rf "$work"' EXIT
jdk="$PWD/.build/android/jdk/Contents/Home/bin"
qr="$PWD/.build/android/downloads/zxing-3.5.3.jar"
[[ "$(shasum -a 256 < "$qr" | cut -d' ' -f1)" == 8d8064c1636fdaef7189dd9055c7d59950a8940a12f2293956446ec3c109fd82 ]]
cache="$PWD/.build/mac/swift-cache"
sample() {
    xcrun swiftc -O -swift-version 5 -target arm64-apple-macosx15.0 \
        -module-cache-path "$cache" mac/Sources/DeskCapture.swift mac/Tests/DeskCaptureTest.swift -o "$work/encoder"
    "$work/encoder" --sample "$1"
}
compile_loop() {
    local name="$1" output="$2"
    shift 2
    xcrun swiftc -O "$@" -swift-version 5 -target arm64-apple-macosx15.0 \
        -module-cache-path "$cache" -import-objc-header mac/Sources/SwipeBridge.h \
        mac/Shared/*.swift mac/Sources/{Trace,Inputs,Session,Diagnostics,ProductLAN,ProductSession,ProductWire,PairingServiceClient,TargetFocus,LiveReceiver,LiveMesh,LiveSocket,LiveWire,PointerDriver,PointerStream,VideoShare,VideoSender,VideoWire}.swift \
        "mac/Tests/$name.swift" "$work/bridge.o" -o "$output"
}
loop=LiveLoop
defines=(-D LOOPBACK_TEST)
mesh=""
if [[ "${1:-}" == --build-mesh ]]; then
    [[ $# == 2 && -d "$2" ]] || { echo '请使用 tools/mesh/build-probes.sh' >&2; exit 2; }
    mesh="$2"
    cache="$PWD/.build/mesh/probe-swift-cache"
elif [[ "${1:-}" == --video || "${1:-}" == --pointer || "${1:-}" == --burst ]]; then
    if [[ "$1" == --pointer ]]; then defines+=(-D POINTER_TEST); fi
    if [[ "$1" == --burst ]]; then defines+=(-D BURST_TEST); fi
    shift
    loop=VideoLoop
    defines+=(-D VIDEO_TEST)
    if [[ $# == 0 ]]; then
        sample "$work/synthetic.h264"
        set -- "$work/synthetic.h264"
    fi
    [[ $# == 1 && -s "$1" ]] || { echo "请使用 --video、--burst 或 --pointer [合成 H.264 样本路径]" >&2; exit 2; }
    set -- "$1" "$work"
fi
mkdir "$work/classes"
"$jdk/javac" --release 8 -encoding UTF-8 -cp "$qr" -d "$work/classes" \
    android/app/src/main/java/dev/leo/touchlab/{LiveClient,LiveWire,LiveMotion,GestureEngine,FullscreenChecks,VideoClient,VideoWire,VideoReorder,AvcFrame,DirectTouch}.java \
    android/app/src/test/java/dev/leo/touchlab/{LiveClientProbe,LiveQrProbe,LiveRecoveryProbe,VideoClientProbe,PointerClientProbe}.java
xcrun clang -O2 -mmacosx-version-min=15 -c mac/Sources/SwipeBridge.c -o "$work/bridge.o"
if [[ -n "$mesh" ]]; then
    "$jdk/jar" cf "$mesh/clients.jar" -C "$work/classes" .
    cp "$qr" "$mesh/zxing.jar"
    if [[ -s .build/redmi-gesture/synthetic.h264 ]]; then
        cp .build/redmi-gesture/synthetic.h264 "$mesh/synthetic.h264"
    else
        sample "$mesh/synthetic.h264"
    fi
    defines+=(-D MESH_TEST mac/Tests/MeshPorts.swift)
    compile_loop LiveLoop "$mesh/gesture.bin" "${defines[@]}"
    defines+=(-D VIDEO_TEST)
    compile_loop VideoLoop "$mesh/video.bin" "${defines[@]}"
    compile_loop VideoLoop "$mesh/pointer.bin" "${defines[@]}" -D POINTER_TEST
    compile_loop VideoLoop "$mesh/burst.bin" "${defines[@]}" -D BURST_TEST
else
    compile_loop "$loop" "$work/loop" "${defines[@]}"
    "$work/loop" "$jdk/java" "$work/classes:$qr" "$@"
fi
