#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
root="$PWD"
out="$root/.build/mac"
# Resolve the local identity before compiling. A missing pinned key is fatal.
identity="$(bash mac/signing.sh)"
if [[ "$identity" == "-" ]]; then
  printf '%s\n' '使用临时签名。重新构建后，macOS 可能需要重新确认录屏权限。' >&2
else
  printf '%s\n' '主程序和检查工具将使用同一代码签名身份。'
fi
mkdir -p "$out/TouchLab.iconset" dist
# Sign outside iCloud Documents. Finder metadata can otherwise invalidate signing.
stage="$(mktemp -d /private/tmp/TouchLabBuild.XXXXXXXX)"
case "${1:-}" in
  "") name=TouchLab; prefix=TouchLab-Mac; ident=dev.leo.touchlab ;;
  --sleep-lab) name=TouchLab-Sleep; prefix="$name"; ident=dev.leo.touchlab.sleepcheck ;;
  *) echo "用法  $0 [--sleep-lab]" >&2; exit 2 ;;
esac
app="$stage/$name.app"
bin="$app/Contents/MacOS"
res="$app/Contents/Resources"
mkdir -p "$bin" "$res"
cp mac/Resources/Info.plist "$app/Contents/Info.plist"
cp mac/Resources/DisplayPreview.jpg "$res/"
plist="$app/Contents/Info.plist"
if [[ "$name" == "TouchLab-Sleep" ]]; then
  plutil -replace CFBundleIdentifier -string "$ident" "$plist"
  plutil -replace CFBundleDisplayName -string '触界 · 熄屏对照' "$plist"
  plutil -replace CFBundleName -string '触界熄屏对照' "$plist"
  plutil -replace CFBundleExecutable -string "$name" "$plist"
  plutil -replace NSScreenCaptureUsageDescription -string '仅在现场手动锁屏且全部熄屏后检查两种采集方式，不保存画面。' "$plist"
  plutil -remove NSAudioCaptureUsageDescription "$plist"
fi
/usr/bin/plutil -lint "$plist"
xcrun swift -module-cache-path "$out/swift-cache" mac/Resources/Icon.swift "$out/TouchLab.iconset" "$res/TouchLab.icns"
if [[ "$name" == "TouchLab-Sleep" ]]; then
  xcrun swiftc -O -target arm64-apple-macosx15.0 -module-cache-path "$out/swift-cache" -swift-version 5 \
    mac/Shared/*.swift mac/Sources/Diagnostics.swift mac/SleepLab/SleepLab.swift -o "$bin/$name"
  xcrun swiftc -O -target arm64-apple-macosx15.0 -module-cache-path "$out/swift-cache" -swift-version 5 \
    -D SLEEP_LAB -module-name TouchProbes mac/Shared/*.swift mac/Probes/{Support,Screen,main}.swift -o "$bin/TouchProbes"
else
tools/mesh/build-client.sh mac
mkdir -p "$app/Contents/Helpers"
cp "$root/.build/mesh/touchmesh-mac" "$app/Contents/Helpers/touchmesh"
codesign --force --sign "$identity" --identifier "$ident.touchmesh" "$app/Contents/Helpers/touchmesh"
xcrun clang -O2 -Wall -Wextra -Wno-unused-parameter -Werror -mmacosx-version-min=15 \
  -c mac/Sources/SwipeBridge.c -o "$out/SwipeBridge.o"
xcrun swiftc -O -target arm64-apple-macosx15.0 -module-cache-path "$out/swift-cache" -swift-version 5 \
  -import-objc-header mac/Sources/SwipeBridge.h mac/Shared/*.swift mac/Sources/*.swift "$out/SwipeBridge.o" -o "$bin/TouchLab"
SWIFT_MODULE_CACHE_PATH="$out/swift-cache" mac/Probes/build.sh "$bin/TouchProbes"
fi
codesign --force --sign "$identity" --identifier "$ident.probes" "$bin/TouchProbes"
codesign --force --sign "$identity" --identifier "$ident" "$app"
codesign --verify --deep --strict --verbose=1 "$app"
ditto -c -k --keepParent --norsrc "$app" "$stage/TouchLab-Mac.zip"
# Documents can acquire FinderInfo again after signing. Validate the ZIP after extraction.
ditto -xk "$stage/TouchLab-Mac.zip" "$stage/verify"
codesign --verify --deep --strict --verbose=1 "$stage/verify/$name.app"
version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")"
# Do not replace a previously shipped, possibly authorized, build with a
# different executable under the same release name. Keep local iterations usable.
folder="$out/$(basename "$stage")"
archive="$root/dist/$prefix-$version.zip"
mv "$stage/TouchLab-Mac.zip" "$stage/$prefix-$version.zip"
mv "$stage" "$folder"
candidate="$folder/$prefix-$version.zip"
if [[ -e "$archive" || -L "$archive" ]]; then
  printf '保留现有安装包  %s\n本次构建位于  %s\n' "$archive" "$candidate"
else
  cp -n "$candidate" "$archive"
  printf '就绪  %s\n' "$archive"
fi
