#!/bin/bash
# Makes the zip to send (the app plus the README) from the app that is already built.
# Does not rebuild the app, so it keeps its permissions on this Mac.
set -e
cd "$(dirname "$0")"
NAME="Nissan Tagging Prep"
APP="$NAME.app"

if [ ! -d "$APP" ]; then
  echo "\"$APP\" is not in this folder yet. Run build.sh first."
  exit 1
fi

DIST="dist"
STAGE="$DIST/$NAME"
rm -rf "$DIST"
mkdir -p "$STAGE"
cp -R "$APP" "$STAGE/"
cp "docs/README.rtf" "$STAGE/README.rtf"
ditto -c -k --sequesterRsrc --keepParent "$STAGE" "$DIST/$NAME.zip"
rm -rf "$STAGE"

echo "To send: $(pwd)/$DIST/$NAME.zip"
open -R "$DIST/$NAME.zip"
