#!/bin/bash
# Compile the Swift hosts and JVM preview clients once. The bridge invokes
# each wrapper with stdin/stdout reserved for the port mapping handshake.
set -euo pipefail
cd "$(dirname "$0")/../.."
out="$PWD/.build/mesh/probes"
mkdir -p "$out"
stage="$(mktemp -d "$out/.stage.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
tools/android/live-test.sh --build-mesh "$stage"
for probe in gesture video pointer burst; do
    cat > "$stage/$probe" <<'WRAPPER'
#!/bin/bash
set -euo pipefail
dir="$(cd "$(dirname "$0")" && pwd)"
probe="${0##*/}"
set -- "$dir/../../android/jdk/Contents/Home/bin/java" "$dir/clients.jar:$dir/zxing.jar"
if [[ "$probe" != gesture ]]; then
    set -- "$@" "$dir/synthetic.h264" "$dir"
fi
exec "$dir/$probe.bin" "$@"
WRAPPER
    chmod +x "$stage/$probe"
done
# Publish only after all variants have compiled, with the launchers last.
mv -f "$stage/"*.jar "$stage/"*.bin "$stage/synthetic.h264" "$out/"
mv -f "$stage/"{gesture,video,pointer,burst} "$out/"
echo "PASS   预演探针已生成于 $out"
