#!/bin/bash
# Prepare an isolated copy of the actual UI binary with an inert probe executable.
# Does not launch the GUI, capture video/audio, lock the screen or modify the source app.
set -euo pipefail
test "$#" = 1
test -f "$1"
dir="$(mktemp -d /private/tmp/TouchLabClick.XXXXXXXX)"
ditto -xk "$1" "$dir"
app="$dir/TouchLab.app"
bin="$app/Contents/MacOS"
plist="$app/Contents/Info.plist"
id="dev.leo.touchlab.clicktest.$(basename "$dir" | cut -d. -f2)"
version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist")"
name="触界按钮测试 $version"
plutil -replace CFBundleIdentifier -string "$id" "$plist"
plutil -replace CFBundleDisplayName -string "$name" "$plist"
plutil -replace CFBundleName -string "$name" "$plist"
cat > "$dir/echo.c" <<'C'
#include <stdio.h>
#include <string.h>
#include <unistd.h>
int main(int argc, char **argv) {
    if (argc != 2) return 64;
    if (!strcmp(argv[1], "codecs")) return 7;
    printf("仅测试按钮，未采集。子进程收到 %s\n", argv[1]);
    fflush(stdout);
    if (!strcmp(argv[1], "asleep")) sleep(15);
    else usleep(400000);
    return 0;
}
C
xcrun clang -Wall -Werror "$dir/echo.c" -o "$dir/echo"
mv "$dir/echo" "$bin/TouchProbes"
codesign --force --sign - --identifier "$id.probe" "$bin/TouchProbes"
codesign --force --sign - "$app"
codesign --verify --strict --deep "$app"
"$bin/TouchProbes" status | grep -F '仅测试按钮'
shasum -a 256 "$bin/TouchLab"
mv "$app" "$dir/$name.app"
printf '%s\n' "$dir/$name.app"
