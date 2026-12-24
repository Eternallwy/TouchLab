#!/bin/bash
# macOS on Apple silicon. All downloads, tools and the private test key stay local.
set -euo pipefail
umask 077
host_path="$PATH"
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
BUILD="$ROOT/.build/android"
CACHE="$BUILD/downloads"
APP="$ROOT/android/app/src"
OUTPUT="${TOUCHLAB_APK_OUTPUT:-$ROOT/dist/TouchLab.apk}"
mkdir -p "$CACHE"
WORK="$(mktemp -d "$BUILD/run.XXXXXXXX")"
trap 'rm -rf "$WORK"' EXIT
HOST_TMPDIR="${TMPDIR:-/private/tmp}"
export TMPDIR="$WORK"
export JAVA_HOME="$BUILD/jdk/Contents/Home"
export PATH="$JAVA_HOME/bin:/usr/bin:/bin:/usr/sbin:/sbin"
unset JAVA_TOOL_OPTIONS JDK_JAVA_OPTIONS _JAVA_OPTIONS CLASSPATH

case "${1:-build}" in
    build|--test|--replay|--prepare|--verify) ;;
    *) echo "Usage: $0 [--prepare|--test|--replay|--verify]" >&2; exit 2 ;;
esac
if [[ "$(uname -sm)" != 'Darwin arm64' ]]; then
    echo "This toolchain targets Apple silicon macOS." >&2; exit 1
fi

checksum() {
    [[ "$(shasum -a 256 < "$1" | cut -d' ' -f1)" == "$2" ]]
}

fetch() {
    local name="$1" url="$2" sha="$3"
    if [[ -f "$CACHE/$name" ]] && checksum "$CACHE/$name" "$sha"; then return; fi
    echo "Downloading $name"
    curl -q --proto '=https' --proto-redir '=https' -fsSL --retry 3 --connect-timeout 20 \
        --max-time 1800 -o "$WORK/$name" "$url"
    if ! checksum "$WORK/$name" "$sha"; then
        echo "SHA-256 mismatch for $name. Build stopped." >&2; exit 1
    fi
    mv "$WORK/$name" "$CACHE/$name"
}

# Public AOSP prebuilts and Google Maven artifacts. No sdkmanager or license prompts.
AOSP="https://android.googlesource.com/platform/prebuilts/sdk/+/3af7c93524be6f51e092b87b17f009f13ee98b43"
GOOGLE="https://dl.google.com/dl/android/maven2/com/android/tools"
fetch jdk17.tgz \
    "https://github.com/adoptium/temurin17-binaries/releases/download/jdk-17.0.21.1%2B2/OpenJDK17U-jdk_aarch64_mac_hotspot_17.0.21.1_2.tar.gz" \
    2a88ccb044a8fb00957be93245da6357c11b55717511509d147cbcc5d93b2109
if [[ ! -x "$JAVA_HOME/bin/javac" ]]; then
    mkdir -p "$BUILD/jdk"
    tar -xzf "$CACHE/jdk17.tgz" --strip-components=1 -C "$BUILD/jdk"
fi

if [[ "${1:-}" == --test || "${1:-}" == --replay || "${1:-build}" == build ]]; then
    mkdir -p "$WORK/tests"
    javac --release 8 -encoding UTF-8 -d "$WORK/tests" \
        "$APP/deviceTest/java/dev/leo/touchlab/NetworkProbe.java" \
        "$APP/test/java/dev/leo/touchlab/NetworkProbeTest.java" \
        "$APP/main/java/dev/leo/touchlab/"{GestureEngine,FullscreenChecks,LabExport,ImeTrial,TouchAudit,LiveWire,LiveClient,LiveMotion,VideoClient,VideoWire,VideoReorder,AvcFrame,VideoPresentation,DirectTouch,MeshSession,SessionCipher,ControlTarget,ImeCommit}.java \
        "$APP/test/java/dev/leo/touchlab/"{GestureEngineTest,FullscreenChecksTest,ImeTrialTest,TouchAuditTest,LiveMotionTest,LiveClientTest,LiveClientProbe,VideoClientTest,VideoClientProbe,AvcFrameTest,VideoPresentationTest,DirectTouchTest,PointerClientProbe,MeshSessionTest,ProductTest}.java
    for suite in ProductTest GestureEngineTest ImeTrialTest TouchAuditTest LiveMotionTest MeshSessionTest NetworkProbeTest LiveClientTest VideoClientTest AvcFrameTest VideoPresentationTest DirectTouchTest; do
        java -ea -cp "$WORK/tests" "dev.leo.touchlab.$suite"
    done
    java -ea -cp "$WORK/tests" dev.leo.touchlab.FullscreenChecksTest "$WORK/results.zip"
    java -ea -cp "$WORK/tests" dev.leo.touchlab.GestureEngineTest --return-tsv > "$WORK/return.tsv"
    cmp "$WORK/return.tsv" "$ROOT/android/fixtures/return.tsv"
    if [[ "${1:-}" == --replay ]]; then
        unzip -q "$WORK/results.zip" -d "$WORK/results"
        TMPDIR="$HOST_TMPDIR" "$ROOT/mac/test.sh" "$WORK/results/left-1.tsv" "$WORK/results/right-2.tsv" "$WORK/results/return-5.tsv"
        exit 0
    fi
    if [[ "${1:-}" == --test ]]; then exit 0; fi
fi

fetch android-35.b64 "$AOSP/35/public/android.jar?format=TEXT" \
    2983733ea44ec808d25ce4cfd64eb48ff32b0cf540921839c2043a0ee8e0b71f
fetch aapt2.jar "$GOOGLE/build/aapt2/8.9.1-12782657/aapt2-8.9.1-12782657-osx.jar" \
    5973b799faa2ba3ff3b20cd93c4af43c09db2aa98ae6407eef9724690b2c3197
fetch r8.jar "$GOOGLE/r8/8.9.35/r8-8.9.35.jar" \
    204b2fc2b0f4e888dc0ef748b58090def1bf4185068d36abbb94841dbc7107a8
fetch zxing-3.5.3.jar "https://repo.maven.apache.org/maven2/com/google/zxing/core/3.5.3/core-3.5.3.jar" \
    8d8064c1636fdaef7189dd9055c7d59950a8940a12f2293956446ec3c109fd82
ZXING="$CACHE/zxing-3.5.3.jar"
fetch apksigner.jar.b64 "$AOSP/tools/darwin/lib/apksigner.jar?format=TEXT" \
    ecf9e18383b036bd26161fdde2516cf079ac1c535e757dc3ff6cacc8248f9132
fetch zipalign.b64 "$AOSP/tools/darwin/bin/zipalign?format=TEXT" \
    d6fc756238535628b371de7c4c67b6448c0dccfc142a2f644cc8bfb4c75429f1
fetch NOTICE.txt.b64 "$AOSP/tools/darwin/bin/NOTICE.txt?format=TEXT" \
    60014d1742228404a117c6dafc2998a61ab9093d10f66f7dc3b48fbae6a2bb51
base64 -D -i "$CACHE/android-35.b64" -o "$WORK/android.jar"
unzip -p "$CACHE/aapt2.jar" aapt2 > "$WORK/aapt2"
for file in zipalign apksigner.jar NOTICE.txt; do
    base64 -D -i "$CACHE/$file.b64" -o "$WORK/$file"
done
chmod 700 "$WORK/aapt2" "$WORK/zipalign"
mv "$WORK"/{android.jar,aapt2,zipalign,apksigner.jar,NOTICE.txt} "$BUILD/"

verify_apk() {
    "$BUILD/zipalign" -c 4 "$1"
    java -jar "$BUILD/apksigner.jar" verify --verbose --print-certs "$1"
    "$BUILD/aapt2" dump badging "$1" > "$WORK/badging"
    grep -F "package: name='dev.leo.touchlab'" "$WORK/badging"
    grep -F "launchable-activity: name='dev.leo.touchlab.MainActivity'" "$WORK/badging"
    grep -F "minSdkVersion:'26'" "$WORK/badging"
    grep -F "targetSdkVersion:'35'" "$WORK/badging"
    grep '^uses-permission:' "$WORK/badging" | sort > "$WORK/permissions"
    diff -u <(printf "uses-permission: name='android.permission.%s'\n" CAMERA INTERNET WAKE_LOCK) "$WORK/permissions"
    "$BUILD/aapt2" dump xmltree "$1" --file AndroidManifest.xml > "$WORK/manifest"
    grep -Eq 'android:extractNativeLibs\([^)]*\)=true$' "$WORK/manifest"
    unzip -tq "$1" classes.dex AndroidManifest.xml resources.arsc ZXing-Apache-2.0.txt lib/arm64-v8a/libtouchmesh.so
    unzip -p "$1" lib/arm64-v8a/libtouchmesh.so > "$WORK/check.so"
    file "$WORK/check.so" | grep -Eq 'ELF 64-bit .*ARM aarch64'
    unzip -p "$1" classes.dex > "$WORK/check.dex"
    if ! LC_ALL=C grep -aqF 'Ldev/leo/touchlab/MainActivity;' "$WORK/check.dex"; then
        echo "MainActivity is missing from classes.dex." >&2; exit 1
    fi
    for class in dev/leo/touchlab/{LiveClient,LiveVideo,DirectTouch,PairScanner,MeshSession,RemoteDesktop,RemoteEditor,SessionStream,RoomClaim} com/google/zxing/qrcode/QRCodeReader; do
        LC_ALL=C grep -aqF "L$class;" "$WORK/check.dex"
    done
}

case "${1:-}" in
    --prepare) java -version; "$BUILD/aapt2" version; java -jar "$BUILD/apksigner.jar" version; exit 0 ;;
    --verify) verify_apk "$OUTPUT"; shasum -a 256 "$OUTPUT"; exit 0 ;;
esac

mkdir -p "$WORK/classes" "$WORK/gen" "$WORK/dex"
PATH="$host_path" "$ROOT/tools/mesh/build-client.sh" android
mkdir -p "$WORK/lib/arm64-v8a"
cp "$ROOT/.build/mesh/libtouchmesh.so" "$WORK/lib/arm64-v8a/"
"$BUILD/aapt2" compile --dir "$APP/main/res" -o "$WORK/res.zip"
"$BUILD/aapt2" link -I "$BUILD/android.jar" --manifest "$APP/main/AndroidManifest.xml" \
    --min-sdk-version 26 --target-sdk-version 35 --java "$WORK/gen" \
    -o "$WORK/unsigned.apk" "$WORK/res.zip"
javac --release 8 -encoding UTF-8 -cp "$BUILD/android.jar:$ZXING" -d "$WORK/classes" \
    "$APP"/main/java/dev/leo/touchlab/*.java "$WORK/gen/dev/leo/touchlab/R.java"
test -f "$WORK/classes/dev/leo/touchlab/MainActivity.class" || {
    echo "Missing compiled launcher activity." >&2; exit 1
}
jar --create --file "$WORK/classes.jar" -C "$WORK/classes" .
java -cp "$CACHE/r8.jar" com.android.tools.r8.D8 --release --min-api 26 \
    --lib "$BUILD/android.jar" --output "$WORK/dex" "$WORK/classes.jar" "$ZXING"
# Avoid time-dependent ZIP metadata when rebuilding with the same local key.
TZ=UTC touch -t 200801010000 "$WORK/dex/classes.dex"
TZ=UTC zip -q -X -j "$WORK/unsigned.apk" "$WORK/dex/classes.dex" "$ROOT/android/licenses/ZXing-Apache-2.0.txt"
(cd "$WORK" && TZ=UTC touch -t 200801010000 lib/arm64-v8a/libtouchmesh.so && TZ=UTC zip -q -X unsigned.apk lib/arm64-v8a/libtouchmesh.so)
"$BUILD/zipalign" 4 "$WORK/unsigned.apk" "$WORK/aligned.apk"

# Never use an existing developer/production signing identity.
SIGN="$BUILD/signing"
mkdir -p "$SIGN"
if [[ ! -e "$SIGN/test.p12" ]]; then
    openssl rand -hex 32 > "$WORK/password"
    keytool -genkeypair -alias touchlab -keyalg RSA -keysize 2048 -validity 10000 \
        -dname "CN=TouchLab Local Test" -storetype PKCS12 \
        -keystore "$WORK/test.p12" -storepass:file "$WORK/password"
    mv "$WORK/password" "$WORK/test.p12" "$SIGN/"
fi
java -jar "$BUILD/apksigner.jar" sign --ks "$SIGN/test.p12" \
    --ks-pass "file:$SIGN/password" --ks-key-alias touchlab --v4-signing-enabled false \
    --out "$WORK/signed.apk" "$WORK/aligned.apk"
verify_apk "$WORK/signed.apk"
mkdir -p "$(dirname "$OUTPUT")"
mv "$WORK/signed.apk" "$OUTPUT"
shasum -a 256 "$OUTPUT"
