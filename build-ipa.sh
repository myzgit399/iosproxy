#!/usr/bin/env bash
# Build a real, installable .ipa from the Xcode project.
# MUST run on macOS with Xcode 15+ (iOS SDK). Produces iosproxy/ProxyServer.ipa.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
PROJECT="$HERE/ProxyServer/ProxyServer.xcodeproj"
OUT="$HERE/build"
IPA="$HERE/ProxyServer.ipa"
SCHEME="ProxyServer"
TEAM="${DEVELOPMENT_TEAM:-}"       # e.g. export DEVELOPMENT_TEAM=ABCDE12345
PROFILE="${PROVISIONING_PROFILE_SPECIFIER:-}"

echo "==> Cleaning"
rm -rf "$OUT"
mkdir -p "$OUT/archive" "$OUT/Payload"

echo "==> Archiving (generic iOS device)"
xcodebuild -project "$PROJECT" -scheme "$SCHEME" \
  -configuration Release -sdk iphoneos \
  -archivePath "$OUT/archive/ProxyServer.xcarchive" \
  ${TEAM:+DEVELOPMENT_TEAM="$TEAM"} \
  ${PROFILE:+PROVISIONING_PROFILE_SPECIFIER="$PROFILE"} \
  CODE_SIGN_STYLE="${CODE_SIGN_STYLE:-Automatic}" \
  archive

echo "==> Exporting IPA"
# Ad-hoc export: installable via sideload (AltStore / Sideloadly / Xcode Devices).
cat > "$OUT/ExportOptions.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key><string>ad-hoc</string>
  <key>signingStyle</key><string>automatic</string>
  ${TEAM:+<key>teamID</key><string>$TEAM</string>}
  <key>stripSwiftSymbols</key><true/>
  <key>compileBitcode</key><false/>
</dict>
</plist>
EOF

xcodebuild -exportArchive \
  -archivePath "$OUT/archive/ProxyServer.xcarchive" \
  -exportPath "$OUT/export" \
  -exportOptionsPlist "$OUT/ExportOptions.plist"

cp "$OUT/export/ProxyServer.ipa" "$IPA"
echo "==> Done: $IPA"
ls -lh "$IPA"
