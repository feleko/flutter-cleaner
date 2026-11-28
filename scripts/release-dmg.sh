#!/bin/zsh
# Builds a Developer ID signed, notarized and stapled DMG: build/FlutterCleaner.dmg
#
# One-time setup:
#   1. Create a "Developer ID Application" certificate (Xcode → Settings → Accounts → Manage Certificates → +).
#   2. Store notarization credentials in the keychain (app-specific password from appleid.apple.com):
#        xcrun notarytool store-credentials flutter-cleaner --apple-id <apple-id> --team-id <team-id>
#
# Usage: scripts/release-dmg.sh
# Environment: TEAM_ID (defaults to the project team), NOTARY_PROFILE (defaults to "flutter-cleaner").
set -euo pipefail

cd "$(dirname "$0")/.."
TEAM_ID="${TEAM_ID:-RGU5NFS65L}"
NOTARY_PROFILE="${NOTARY_PROFILE:-flutter-cleaner}"
APP="FlutterCleaner"
OUT="build/release"
DMG="build/$APP.dmg"

IDENTITY=$(security find-identity -v -p codesigning | grep "Developer ID Application" | grep "($TEAM_ID)" | head -1 | sed -E 's/.*"(.*)"/\1/' || true)
if [[ -z "$IDENTITY" ]]; then
  echo "No 'Developer ID Application' certificate for team $TEAM_ID in the keychain. See the setup notes at the top of this script." >&2
  exit 1
fi
if ! xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1; then
  echo "Notary profile '$NOTARY_PROFILE' not found. Run: xcrun notarytool store-credentials $NOTARY_PROFILE --apple-id <apple-id> --team-id $TEAM_ID" >&2
  exit 1
fi

rm -rf "$OUT" "$DMG"
mkdir -p "$OUT"

echo "==> Archiving"
xcodebuild archive -quiet \
  -project "$APP.xcodeproj" -scheme "$APP" -configuration Release \
  -destination "generic/platform=macOS" \
  -archivePath "$OUT/$APP.xcarchive" \
  DEVELOPMENT_TEAM="$TEAM_ID"

echo "==> Exporting with Developer ID"
cat > "$OUT/ExportOptions.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>method</key><string>developer-id</string>
  <key>teamID</key><string>$TEAM_ID</string>
  <key>signingStyle</key><string>automatic</string>
</dict></plist>
EOF
xcodebuild -exportArchive -quiet \
  -archivePath "$OUT/$APP.xcarchive" \
  -exportOptionsPlist "$OUT/ExportOptions.plist" \
  -exportPath "$OUT/export"

echo "==> Building DMG"
STAGE="$OUT/dmg"
mkdir -p "$STAGE"
cp -R "$OUT/export/$APP.app" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
hdiutil create -quiet -volname "Flutter Cleaner" -srcfolder "$STAGE" -fs HFS+ -format UDZO -ov "$DMG"
codesign --sign "$IDENTITY" --timestamp "$DMG"

echo "==> Notarizing (takes a few minutes)"
RESULT=$(xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait --output-format json)
STATUS=$(echo "$RESULT" | /usr/bin/python3 -c 'import json,sys; print(json.load(sys.stdin).get("status",""))')
if [[ "$STATUS" != "Accepted" ]]; then
  ID=$(echo "$RESULT" | /usr/bin/python3 -c 'import json,sys; print(json.load(sys.stdin).get("id",""))')
  echo "Notarization failed: $STATUS" >&2
  xcrun notarytool log "$ID" --keychain-profile "$NOTARY_PROFILE" >&2
  exit 1
fi
xcrun stapler staple "$DMG"

echo "==> Verifying"
spctl --assess --type open --context context:primary-signature -v "$DMG"
VERSION=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" "$OUT/export/$APP.app/Contents/Info.plist")
echo "Done: $DMG (version $VERSION)"
echo "Upload: gh release create v$VERSION $DMG --title \"Flutter Cleaner $VERSION\""
