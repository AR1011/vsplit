#!/bin/bash
# Build the release binary and assemble build/VSplit.app.
#
# Environment variables:
#   SIGN_ID   codesign identity (default "-": ad-hoc with explicit designated requirement on dev.vsplit.app
#             so Screen Recording and Accessibility TCC grants survive rebuilds; pass a "Developer ID Application: ..."
#             identity for hardened runtime + timestamp signing).
#   VERSION   CFBundleShortVersionString (default: 0.1.0)
#   BUILD     CFBundleVersion (default: 1)
set -euo pipefail
cd "$(dirname "$0")/.."

SIGN_ID=${SIGN_ID:--}
VERSION=${VERSION:-0.1.0}
BUILD=${BUILD:-1}
BUNDLE_ID=${BUNDLE_ID:-dev.vsplit.app}

[[ "$BUNDLE_ID" =~ ^[A-Za-z0-9.-]+$ ]] || { echo "bundle.sh: invalid BUNDLE_ID: $BUNDLE_ID" >&2; exit 1; }
[[ "$VERSION" =~ ^[0-9]+(\.[0-9]+){1,2}$ ]] || { echo "bundle.sh: invalid VERSION: $VERSION" >&2; exit 1; }
[[ "$BUILD" =~ ^[0-9]+(\.[0-9]+)*$ ]] || { echo "bundle.sh: invalid BUILD: $BUILD" >&2; exit 1; }

blog=$(mktemp -t vsplit-bundle)
icon_tmp=""
cleanup() {
  rm -f "$blog"
  if [ -n "$icon_tmp" ]; then
    rm -rf "$icon_tmp"
  fi
}
trap cleanup EXIT

if ! swift build -c release >"$blog" 2>&1; then
  grep -E "error:" "$blog" | head -40 >&2 || cat "$blog" >&2
  echo "bundle.sh: release build failed" >&2
  exit 1
fi
grep -E "Build complete" "$blog" | tail -3 || true

APP=build/VSplit.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/VSplit "$APP/Contents/MacOS/VSplit"

# Generate AppIcon.icns via scripts/app-icon.swift; cached in build/ until app-icon.swift changes.
ICNS=build/AppIcon.icns
if [ ! -f "$ICNS" ] || [ scripts/app-icon.swift -nt "$ICNS" ]; then
  icon_tmp=$(mktemp -d -t vsplit-icon)
  iconset="$icon_tmp/AppIcon.iconset"
  swift scripts/app-icon.swift "$iconset"
  mkdir -p build
  iconutil -c icns "$iconset" -o "$ICNS"
  rm -rf "$icon_tmp"
  icon_tmp=""
fi
cp "$ICNS" "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
<key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
<key>CFBundleName</key><string>VSplit</string>
<key>CFBundleDisplayName</key><string>VSplit</string>
<key>CFBundleExecutable</key><string>VSplit</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$VERSION</string>
<key>CFBundleVersion</key><string>$BUILD</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>NSHumanReadableCopyright</key><string>Copyright © 2026 AR1011. MIT License.</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>LSUIElement</key><true/>
<key>NSHighResolutionCapable</key><true/>
<key>NSScreenCaptureUsageDescription</key><string>VSplit captures its virtual displays and composites them side by side onto your physical monitor.</string>
</dict></plist>
PL
plutil -lint -s "$APP/Contents/Info.plist"

# Strip provenance/finder extended attributes so strict codesign verification stays clean.
xattr -cr "$APP"

if [ "$SIGN_ID" = "-" ]; then
  codesign -f -s - -i "$BUNDLE_ID" -r="designated => identifier \"$BUNDLE_ID\"" "$APP"
else
  codesign -f -s "$SIGN_ID" --options runtime --timestamp -i "$BUNDLE_ID" "$APP"
fi

codesign --verify --strict --deep "$APP"
codesign -d -r- "$APP" 2>&1 | grep designated | sed 's/^/VSplit: /'
echo "built $APP"
