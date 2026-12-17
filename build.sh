#!/bin/bash
# Builds "Nissan Tagging Prep.app", then runs package.sh to make the zip you can send to someone else.
set -e
cd "$(dirname "$0")"
NAME="Nissan Tagging Prep"
APP="$NAME.app"
EXE="NissanTaggingPrep"
MIN_OS="13.0"

if ! command -v swiftc >/dev/null; then
  echo "swiftc not found. Run: xcode-select --install"
  exit 1
fi

# Compile first. If this fails, the app you already have is left alone.
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
echo "Compiling for Apple silicon..."
swiftc -O -parse-as-library -target "arm64-apple-macos$MIN_OS" NissanTaggingPrep.swift -o "$TMP/arm64"

# Intel Macs too, if this Mac's tools can still build for them.
echo "Compiling for Intel..."
if swiftc -O -parse-as-library -target "x86_64-apple-macos$MIN_OS" NissanTaggingPrep.swift -o "$TMP/x86_64" 2>"$TMP/intel.log" \
   && lipo -create "$TMP/arm64" "$TMP/x86_64" -output "$TMP/$EXE" 2>>"$TMP/intel.log"; then
  RUNS_ON="Apple silicon and Intel Macs"
else
  cp "$TMP/arm64" "$TMP/$EXE"
  RUNS_ON="Apple silicon Macs only (this Mac could not build the Intel version)"
fi

# Close any copy that is still open, so the new build is the one you see.
pkill -x "$EXE" 2>/dev/null || true
pkill -x BaseVideoFinder 2>/dev/null || true

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
mv "$TMP/$EXE" "$APP/Contents/MacOS/$EXE"
cp nissan_logo.png "$APP/Contents/Resources/nissan_logo.png"
cp AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp ptsl_helper.py "$APP/Contents/Resources/ptsl_helper.py"

cat > "$APP/Contents/Info.plist" << PLIST_EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key><string>$EXE</string>
  <key>CFBundleIdentifier</key><string>com.mixedbybrendan.nissantaggingprep</string>
  <key>CFBundleName</key><string>$NAME</string>
  <key>CFBundleDisplayName</key><string>$NAME</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.7</string>
  <key>CFBundleVersion</key><string>1.7</string>
  <key>LSMinimumSystemVersion</key><string>$MIN_OS</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>NSNetworkVolumesUsageDescription</key><string>$NAME reads the assets folder (read-only) to find base videos.</string>
  <key>NSRemovableVolumesUsageDescription</key><string>$NAME reads the assets folder (read-only) to find base videos.</string>
</dict>
</plist>
PLIST_EOF

codesign --force --deep --sign - "$APP"
touch "$APP"

echo ""
echo "Built:   $(pwd)/$APP"
echo "Runs on: $RUNS_ON, macOS $MIN_OS or later"

# The zip to send: the app plus the README for the person receiving it.
./package.sh
open "$APP"
