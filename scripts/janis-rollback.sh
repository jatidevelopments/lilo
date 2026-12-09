#!/bin/sh
# janis: puts back the Lilo Janis app and data that the last `make install` backed up (R-F2).
set -eu
APP="/Applications/Lilo Janis.app"
DATA="$HOME/Library/Application Support/Lilo-Janis"
[ -d "$APP.previous" ] || { echo "no backup at $APP.previous" >&2; exit 1; }
if pgrep -f "$APP/Contents/MacOS/" >/dev/null; then echo "quit Lilo Janis first" >&2; exit 1; fi
rm -rf "$APP.failed" "$DATA.failed"
mv "$APP" "$APP.failed"
mv "$APP.previous" "$APP"
if [ -d "$DATA.previous" ]; then
    [ -d "$DATA" ] && mv "$DATA" "$DATA.failed"
    mv "$DATA.previous" "$DATA"
fi
echo "Restored the previous Lilo Janis; the failed update is kept as *.failed"
