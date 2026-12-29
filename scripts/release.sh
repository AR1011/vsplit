#!/bin/bash
# Build, sign, notarize, and publish a release of VSplit as a drag-to-Applications DMG and ZIP.
#
# Usage:
#   scripts/release.sh 0.1.0               build, sign, notarize, verify, then ask before publishing
#   scripts/release.sh 0.1.0 --no-publish  same, but stop before tagging; outputs remain in build/release/0.1.0
#   scripts/release.sh 0.1.0 --yes         publish without prompting
#   scripts/release.sh 0.1.0 --dry-run     build, sign, and package only (no notarization, no git checks)
#
# Environment variables:
#   SIGN_ID         codesign identity (defaults to the first "Developer ID Application" identity in keychain)
#   NOTARY_PROFILE  xcrun notarytool keychain profile name (default: vsplit-notary)
#   BUILD           CFBundleVersion (default: VERSION)
set -euo pipefail
cd "$(dirname "$0")/.."

die() { echo "release.sh: $*" >&2; exit 1; }
step() { printf '\n== %s\n' "$*"; }

VERSION="" PUBLISH=1 DRY=0 YES=0
for a in "$@"; do
  case "$a" in
    --no-publish) PUBLISH=0 ;;
    --dry-run) DRY=1 PUBLISH=0 ;;
    --yes) YES=1 ;;
    -h|--help) sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*) die "unknown option $a" ;;
    *) [ -z "$VERSION" ] || die "give one version"; VERSION=$a ;;
  esac
done
[ -n "$VERSION" ] || die "usage: scripts/release.sh <version> [--no-publish | --dry-run] [--yes]"
[[ "$VERSION" =~ ^[0-9]+(\.[0-9]+){1,2}$ ]] || die "version must look like 0.1.0 or 1.0, not $VERSION"

BUILD=${BUILD:-$VERSION}
TAG=v$VERSION
NOTARY_PROFILE=${NOTARY_PROFILE:-vsplit-notary}
NAME=VSplit-$VERSION
OUT=build/release/$VERSION
if [ $DRY = 1 ]; then
  NAME=$NAME-dryrun
  OUT=build/release/$VERSION-dryrun
fi
APP=build/VSplit.app
DMG=$OUT/$NAME.dmg
ZIP=$OUT/$NAME.zip

if [ -z "${SIGN_ID:-}" ]; then
  SIGN_ID=$(security find-identity -v -p codesigning | sed -n 's/.*"\(Developer ID Application: .*\)"$/\1/p' | head -1)
  [ -n "$SIGN_ID" ] || die "no Developer ID Application identity in the keychain"
fi
TEAM=$(sed -n 's/.*(\([A-Z0-9]*\))$/\1/p' <<<"$SIGN_ID")
[ -n "$TEAM" ] || die "cannot parse team ID from SIGN_ID ($SIGN_ID)"

if [ $DRY = 0 ]; then
  xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1 ||
    die "notarytool profile '$NOTARY_PROFILE' not found; run xcrun notarytool store-credentials"
fi

SOURCE_SHA=""
if [ $PUBLISH = 1 ]; then
  git remote get-url origin >/dev/null 2>&1 || die "no origin remote configured"
  [ -z "$(git status --porcelain)" ] || die "working tree has uncommitted changes"
  git fetch -q origin
  SOURCE_SHA=$(git rev-parse HEAD)
  [ "$SOURCE_SHA" = "$(git rev-parse origin/main)" ] || die "HEAD does not match origin/main"
  git rev-parse -q --verify "refs/tags/$TAG" >/dev/null && die "tag $TAG already exists locally"
  git ls-remote --exit-code --tags origin "refs/tags/$TAG" >/dev/null && die "tag $TAG already exists on origin"
  REPO=$(gh repo view --json nameWithOwner -q .nameWithOwner) || die "gh cannot read repository (check gh auth status)"
  gh release view "$TAG" -R "$REPO" >/dev/null 2>&1 && die "release $TAG already exists on $REPO"
fi

step "Build $VERSION ($BUILD), signed by $SIGN_ID"
SIGN_ID="$SIGN_ID" VERSION="$VERSION" BUILD="$BUILD" scripts/bundle.sh

d=$(codesign -dvv "$APP" 2>&1)
grep -q "^TeamIdentifier=$TEAM\$" <<<"$d" && grep -q '^CodeDirectory .*(runtime)' <<<"$d" && grep -q '^Timestamp=' <<<"$d" ||
  die "$APP is not signed with team $TEAM, hardened runtime, and timestamp"
lipo -archs "$APP/Contents/MacOS/VSplit" | grep -qw arm64 ||
  die "$APP binary is not built for arm64"

rm -rf "$OUT"
mkdir -p "$OUT"

notarize() {
  local json id status
  json=$(xcrun notarytool submit "$1" --keychain-profile "$NOTARY_PROFILE" --output-format json) ||
    die "upload of $1 failed: $json"
  id=$(plutil -extract id raw -o - - <<<"$json")
  echo "submitted $1 as $id; waiting..."
  xcrun notarytool wait "$id" --keychain-profile "$NOTARY_PROFILE" --timeout 3h >/dev/null 2>&1 || true
  status=$(xcrun notarytool info "$id" --keychain-profile "$NOTARY_PROFILE" --output-format json |
    plutil -extract status raw -o - -)
  echo "$1: $status"
  if [ "$status" != Accepted ]; then
    xcrun notarytool log "$id" --keychain-profile "$NOTARY_PROFILE" >&2 || true
    die "Apple notarization failed for $1 ($status)"
  fi
}

if [ $DRY = 0 ]; then
  step "Notarize VSplit.app"
  ditto -c -k --keepParent "$APP" "$OUT/notarize-app.zip"
  notarize "$OUT/notarize-app.zip"
  rm -f "$OUT/notarize-app.zip"
  xcrun stapler staple -q "$APP"
  xcrun stapler validate -q "$APP"
fi

step "Create Disk Image"
STAGE=$(mktemp -d -t vsplit-dmg)
MNT=""
VERIFY_MNT=""
VERIFY_ZIP=""
cleanup() {
  if [ -n "$MNT" ]; then
    hdiutil detach -quiet "$MNT" 2>/dev/null || hdiutil detach -force -quiet "$MNT" 2>/dev/null || true
  fi
  if [ -n "$VERIFY_MNT" ]; then
    hdiutil detach -quiet "$VERIFY_MNT" 2>/dev/null || hdiutil detach -force -quiet "$VERIFY_MNT" 2>/dev/null || true
    rmdir "$VERIFY_MNT" 2>/dev/null || true
  fi
  if [ -n "$VERIFY_ZIP" ]; then
    rm -rf "$VERIFY_ZIP"
  fi
  rm -rf "$STAGE"
  rm -f "$OUT/rw.dmg" "$OUT/notarize-app.zip"
}
trap cleanup EXIT

ditto "$APP" "$STAGE/VSplit.app"
ln -s /Applications "$STAGE/Applications"
mkdir "$STAGE/.background"
swift scripts/dmg-background.swift "$STAGE/bg1.png" 1
swift scripts/dmg-background.swift "$STAGE/bg2.png" 2
tiffutil -cathidpicheck "$STAGE/bg1.png" "$STAGE/bg2.png" -out "$STAGE/.background/background.tiff" >/dev/null 2>&1
rm "$STAGE/bg1.png" "$STAGE/bg2.png"

[ -e /Volumes/VSplit ] && die "eject /Volumes/VSplit first"
hdiutil create -quiet -volname VSplit -srcfolder "$STAGE" -fs HFS+ -format UDRW -ov "$OUT/rw.dmg"
hdiutil attach -quiet -readwrite -noverify -noautoopen -mountpoint /Volumes/VSplit "$OUT/rw.dmg"
MNT=/Volumes/VSplit

osascript >/dev/null <<'AS' || echo "release.sh: could not lay out DMG window; using Finder defaults" >&2
with timeout of 90 seconds
  tell application "Finder"
    repeat 20 times
      if exists disk "VSplit" then exit repeat
      delay 0.25
    end repeat
    tell disk "VSplit"
      open
      repeat 20 times
        if exists container window then exit repeat
        delay 0.25
      end repeat
      set current view of container window to icon view
      set toolbar visible of container window to false
      set statusbar visible of container window to false
      set bounds of container window to {200, 120, 740, 528}
      set vo to icon view options of container window
      set arrangement of vo to not arranged
      set icon size of vo to 128
      set text size of vo to 13
      set background picture of vo to file ".background:background.tiff"
      repeat 20 times
        if (exists item "VSplit.app") and (exists item "Applications") then exit repeat
        delay 0.25
      end repeat
      set position of item "VSplit.app" of container window to {140, 170}
      set position of item "Applications" of container window to {400, 170}
      close
      open
      delay 1
      tell container window
        set statusbar visible to true
        set bounds to {200, 120, 730, 518}
      end tell
      update without registering applications
    end tell
    delay 1
    tell disk "VSplit"
      tell container window
        set statusbar visible to false
        set bounds to {200, 120, 740, 528}
      end tell
      update without registering applications
    end tell
    delay 2
    tell disk "VSplit" to close
  end tell
end timeout
AS

sync
hdiutil detach -quiet "$MNT"
MNT=""
hdiutil convert -quiet "$OUT/rw.dmg" -format UDZO -imagekey zlib-level=9 -ov -o "$DMG"
rm -f "$OUT/rw.dmg"
codesign -s "$SIGN_ID" --timestamp -i dev.vsplit.dmg "$DMG"

if [ $DRY = 0 ]; then
  notarize "$DMG"
  xcrun stapler staple -q "$DMG"
fi
ditto -c -k --keepParent "$APP" "$ZIP"

step "Verify"
codesign --verify --strict "$DMG"
VERIFY_MNT=$(mktemp -d -t vsplit-mnt)
hdiutil attach -quiet -nobrowse -readonly -mountpoint "$VERIFY_MNT" "$DMG"
[ -d "$VERIFY_MNT/VSplit.app" ] && [ -L "$VERIFY_MNT/Applications" ] || die "DMG missing VSplit.app or Applications symlink"
codesign --verify --strict --deep "$VERIFY_MNT/VSplit.app"
if [ $DRY = 0 ]; then
  xcrun stapler validate -q "$DMG"
  spctl -a -t open --context context:primary-signature -vv "$DMG" 2>&1 | grep -q 'source=Notarized Developer ID' ||
    die "Gatekeeper rejected $DMG"
  spctl -a -vv "$VERIFY_MNT/VSplit.app" 2>&1 | grep -q 'source=Notarized Developer ID' ||
    die "Gatekeeper rejected VSplit.app"
fi
hdiutil detach -quiet "$VERIFY_MNT" || hdiutil detach -force -quiet "$VERIFY_MNT"
rmdir "$VERIFY_MNT"
VERIFY_MNT=""

VERIFY_ZIP=$(mktemp -d -t vsplit-zip)
ditto -x -k "$ZIP" "$VERIFY_ZIP"
[ -d "$VERIFY_ZIP/VSplit.app" ] || die "ZIP missing VSplit.app"
codesign --verify --strict --deep "$VERIFY_ZIP/VSplit.app"
if [ $DRY = 0 ]; then
  xcrun stapler validate -q "$VERIFY_ZIP/VSplit.app"
fi
rm -rf "$VERIFY_ZIP"
VERIFY_ZIP=""

(cd "$OUT" && shasum -a 256 "$NAME.dmg" "$NAME.zip" >SHA256SUMS)
cat "$OUT/SHA256SUMS"

if [ $PUBLISH = 0 ]; then
  step "Done (not published): $OUT"
  exit 0
fi

PREV=$(git describe --tags --abbrev=0 2>/dev/null || true)
NOTES=$OUT/notes.md
{
  echo "**Install:** open \`$NAME.dmg\` and drag VSplit to Applications. Requires macOS 14 or later on Apple Silicon."
  echo
  echo "Signed with a Developer ID and notarized by Apple."
  echo
  echo "## Changes"
  git log --format='- %s' ${PREV:+"$PREV..HEAD"}
  echo
  echo "## SHA-256"
  echo '```'
  cat "$OUT/SHA256SUMS"
  echo '```'
} >"$NOTES"

step "Publish $TAG to $REPO"
cat "$NOTES"
if [ $YES = 0 ]; then
  [ -t 0 ] || die "not a terminal; pass --yes to publish without asking"
  read -r -p "Publish $TAG to $REPO? [y/N] " ans
  [ "$ans" = y ] || [ "$ans" = Y ] || { echo "not published; artifacts in $OUT"; exit 0; }
fi
[ "$(git rev-parse HEAD)" = "$SOURCE_SHA" ] || die "HEAD moved during build (expected $SOURCE_SHA)"
git tag -a "$TAG" "$SOURCE_SHA" -m "VSplit $VERSION"
git push -q origin "$TAG"
gh release create "$TAG" "$DMG" "$ZIP" "$OUT/SHA256SUMS" -R "$REPO" --verify-tag --title "VSplit $VERSION" --notes-file "$NOTES"
