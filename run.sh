#!/bin/sh
# Builds what changed, installs the app, starts the Mac side and opens the app on the tablet.
# Extra arguments go to the Mac tool, e.g. ./run.sh --no-hidpi --bitrate 15
set -e
cd "$(dirname "$0")"
ADB=${ADB:-$(command -v adb || echo /opt/homebrew/bin/adb)}
export ADB
JDK17=$(/usr/libexec/java_home -v 17 2>/dev/null || echo /opt/homebrew/opt/openjdk@17/libexec/openjdk.jdk/Contents/Home)
PORT=27183
BIN=mac/.build/tabletdisplay
APK=android/app/build/outputs/apk/debug/app-debug.apk
INSTALLED=android/app/build/.installed

if [ ! -x "$BIN" ] || [ -n "$(find mac/Sources mac/build.sh -newer "$BIN")" ]; then
    echo "building Mac tool..."
    mac/build.sh
fi

if [ ! -f android/local.properties ]; then
    echo "sdk.dir=${ANDROID_HOME:-$HOME/Library/Android/sdk}" > android/local.properties
fi
if [ ! -f "$APK" ] || [ -n "$(find android/app/src android/app/build.gradle.kts -newer "$APK")" ]; then
    echo "building Android app..."
    (cd android && JAVA_HOME="$JDK17" ./gradlew -q assembleDebug)
fi

echo "waiting for the tablet on adb..."
"$ADB" wait-for-device
if [ ! -f "$INSTALLED" ] || [ "$APK" -nt "$INSTALLED" ]; then
    "$ADB" install -r "$APK" >/dev/null
    touch "$INSTALLED"
fi
"$ADB" reverse tcp:$PORT tcp:$PORT >/dev/null

"$BIN" "$@" &
MAC=$!
(
    while kill -0 $MAC 2>/dev/null; do
        "$ADB" wait-for-device logcat -T 1 -v time -s TabletDisplay:I 2>/dev/null | grep --line-buffered TabletDisplay
        sleep 1
    done
) &
LOGS=$!
stop_logs() { pkill -P $LOGS 2>/dev/null; kill $LOGS 2>/dev/null; }
trap 'kill -INT $MAC 2>/dev/null; wait $MAC; stop_logs; exit 0' INT TERM HUP

sleep 2
"$ADB" shell am start -n dev.tabletdisplay/.MainActivity >/dev/null
wait $MAC
stop_logs
