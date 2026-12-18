#!/bin/sh
set -e
ROOT=$(cd "$(dirname "$0")/.." && pwd)
APP="${1:-$HOME/Applications/Tablet Display.app}"
ICON=/System/Library/CoreServices/CoreTypes.bundle/Contents/Resources/com.apple.ipad.icns

mkdir -p "$(dirname "$APP")"
rm -rf "$APP"
osacompile -o "$APP" -e "
on run
	if (do shell script \"pgrep -x tabletdisplay >/dev/null && echo yes || echo no\") is \"no\" then
		do shell script \"open -a Terminal \" & quoted form of \"$ROOT/run.sh\"
	else
		tell application \"Terminal\" to activate
	end if
end run"
if [ -f "$ICON" ]; then
    cp "$ICON" "$APP/Contents/Resources/applet.icns"
    rm -f "$APP/Contents/Resources/Assets.car"
    /usr/libexec/PlistBuddy -c "Delete :CFBundleIconName" "$APP/Contents/Info.plist" 2>/dev/null || true
    codesign -f -s - "$APP" 2>/dev/null
    touch "$APP"
fi
echo "created $APP"
