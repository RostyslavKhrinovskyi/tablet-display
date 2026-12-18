#!/bin/sh
set -e
cd "$(dirname "$0")"
JDK17=$(/usr/libexec/java_home -v 17 2>/dev/null || echo /opt/homebrew/opt/openjdk@17/libexec/openjdk.jdk/Contents/Home)
OUT=dist/tablet-display

mac/build.sh
if [ ! -f android/local.properties ]; then
    echo "sdk.dir=${ANDROID_HOME:-$HOME/Library/Android/sdk}" > android/local.properties
fi
(cd android && JAVA_HOME="$JDK17" ./gradlew -q assembleDebug)

rm -rf dist
mkdir -p "$OUT/mac"
cp mac/.build/tabletdisplay run.sh LICENSE "$OUT/"
cp android/app/build/outputs/apk/debug/app-debug.apk "$OUT/tablet-display.apk"
cp mac/make-launcher.sh "$OUT/mac/"
(cd dist && zip -qr tablet-display.zip tablet-display)
echo "created dist/tablet-display.zip"
