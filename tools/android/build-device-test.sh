#!/bin/bash
# Offline, self-instrumented APK. Never install it or replace the release APK here.
set -euo pipefail
umask 077
host_path="$PATH"
cd "$(dirname "$0")/../.."
build="$PWD/.build/android"
src="$PWD/android/app/src"
out="$PWD/.build/redmi-gesture"
output="${TOUCHLAB_APK_OUTPUT:-$out/probe.apk}"
mkdir -p "$out"
work="$(mktemp -d "$out/build.XXXXXXXX")"
trap 'rm -rf "$work"' EXIT
export JAVA_HOME="$build/jdk/Contents/Home"
export PATH="$JAVA_HOME/bin:/usr/bin:/bin:/usr/sbin:/sbin" TMPDIR="$work"
unset JAVA_TOOL_OPTIONS JDK_JAVA_OPTIONS _JAVA_OPTIONS CLASSPATH
zxing="$build/downloads/zxing-3.5.3.jar"
sign="$build/signing"
for file in "$build"/{android.jar,aapt2,apksigner.jar,zipalign,downloads/r8.jar} "$JAVA_HOME/bin/javac" "$zxing" "$sign"/{test.p12,password}; do
    [[ -r "$file" ]] || { echo "Missing local build dependency  $file" >&2; exit 1; }
done

mkdir -p "$work"/{gen,classes,dex}
PATH="$host_path" tools/mesh/build-client.sh android
mkdir -p "$work/lib/arm64-v8a"
cp .build/mesh/libtouchmesh.so "$work/lib/arm64-v8a/"
"$build/aapt2" compile --dir "$src/main/res" -o "$work/res.zip"
"$build/aapt2" link -I "$build/android.jar" --manifest "$src/deviceTest/AndroidManifest.xml" \
    --min-sdk-version 26 --target-sdk-version 35 --custom-package dev.leo.touchlab \
    --java "$work/gen" -o "$work/unsigned.apk" "$work/res.zip"
javac --release 8 -encoding UTF-8 -cp "$build/android.jar:$zxing" -d "$work/classes" \
    "$src"/{main,deviceTest}/java/dev/leo/touchlab/*.java "$work/gen/dev/leo/touchlab/R.java"
jar --create --file "$work/classes.jar" -C "$work/classes" .
java -cp "$build/downloads/r8.jar" com.android.tools.r8.D8 --release --min-api 26 \
    --lib "$build/android.jar" --output "$work/dex" "$work/classes.jar" "$zxing"
TZ=UTC touch -t 200801010000 "$work/dex/classes.dex"
TZ=UTC zip -q -X -j "$work/unsigned.apk" "$work/dex/classes.dex" android/licenses/ZXing-Apache-2.0.txt
(cd "$work" && TZ=UTC touch -t 200801010000 lib/arm64-v8a/libtouchmesh.so && TZ=UTC zip -q -X unsigned.apk lib/arm64-v8a/libtouchmesh.so)
"$build/zipalign" 4 "$work/unsigned.apk" "$work/aligned.apk"
apk="$work/probe.apk"
java -jar "$build/apksigner.jar" sign --ks "$sign/test.p12" --ks-pass "file:$sign/password" \
    --ks-key-alias touchlab --v4-signing-enabled false --out "$apk" "$work/aligned.apk"

"$build/zipalign" -c 4 "$apk"
java -jar "$build/apksigner.jar" verify --print-certs "$apk"
"$build/aapt2" dump badging "$apk" > "$work/badging"
grep -F "package: name='dev.leo.touchlab.devicetest'" "$work/badging"
if grep -q '^launchable-activity:' "$work/badging"; then echo 'Unexpected launcher' >&2; exit 1; fi
diff -u <(printf "uses-permission: name='android.permission.%s'\n" INTERNET WAKE_LOCK) \
        <(grep '^uses-permission:' "$work/badging" | sort)
"$build/aapt2" dump xmltree "$apk" --file AndroidManifest.xml > "$work/manifest"
grep -F 'android:targetPackage' "$work/manifest" | grep -F '"dev.leo.touchlab.devicetest"'
grep -F 'android:name' "$work/manifest" | grep -F '"dev.leo.touchlab.DeviceTest"'
grep -F 'android:name' "$work/manifest" | grep -F '"dev.leo.touchlab.MainActivity"'
grep -Eq 'android:testOnly\([^)]*\)=true$' "$work/manifest"
grep -Eq 'android:exported\([^)]*\)=false$' "$work/manifest"
grep -Eq 'android:extractNativeLibs\([^)]*\)=true$' "$work/manifest"
unzip -tq "$apk" classes.dex AndroidManifest.xml resources.arsc ZXing-Apache-2.0.txt lib/arm64-v8a/libtouchmesh.so
unzip -p "$apk" lib/arm64-v8a/libtouchmesh.so | cmp "$work/lib/arm64-v8a/libtouchmesh.so" -
unzip -p "$apk" classes.dex > "$work/check.dex"
for class in MainActivity DeviceTest RedmiGestures LiveVideo LiveClient MeshSession; do
    LC_ALL=C grep -aqF "Ldev/leo/touchlab/$class;" "$work/check.dex"
done
mkdir -p "$(dirname "$output")"
mv "$apk" "$output"
shasum -a 256 "$output"
