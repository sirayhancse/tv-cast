#!/bin/zsh
# Builds "TV Cast.app" onto the Desktop. Re-run after editing TVCast.swift.
set -e
cd "${0:A:h}"
APP="$HOME/Desktop/TV Cast.app"
B="$PWD/build"
rm -rf $B && mkdir -p $B/AppIcon.iconset

swift make-icon.swift $B/icon.png
for s in 16 32 128 256 512; do
  sips -z $s $s $B/icon.png --out $B/AppIcon.iconset/icon_${s}x${s}.png >/dev/null
  sips -z $((s*2)) $((s*2)) $B/icon.png --out $B/AppIcon.iconset/icon_${s}x${s}@2x.png >/dev/null
done
iconutil -c icns $B/AppIcon.iconset -o $B/AppIcon.icns

swiftc -O -swift-version 5 -parse-as-library -target arm64-apple-macos14.0 TVCast.swift -o $B/TVCast

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp $B/TVCast "$APP/Contents/MacOS/TVCast"
cp $B/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp tvd.py "$APP/Contents/Resources/tvd.py"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>TV Cast</string>
  <key>CFBundleDisplayName</key><string>TV Cast</string>
  <key>CFBundleIdentifier</key><string>local.tvcast</string>
  <key>CFBundleExecutable</key><string>TVCast</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>LSApplicationCategoryType</key><string>public.app-category.video</string>
  <key>NSAppleEventsUsageDescription</key><string>Used to ask for your password to keep the Mac awake with the lid closed.</string>
  <key>NSLocalNetworkUsageDescription</key><string>TV Cast talks to your TV on the local network.</string>
  <key>CFBundleDocumentTypes</key><array><dict>
    <key>CFBundleTypeName</key><string>Video</string>
    <key>CFBundleTypeRole</key><string>Viewer</string>
    <key>LSHandlerRank</key><string>Alternate</string>
    <key>LSItemContentTypes</key><array><string>public.movie</string><string>org.matroska.mkv</string></array>
  </dict></array>
</dict></plist>
PLIST
codesign --force --deep -s - "$APP"
touch "$APP"
echo "Built: $APP"
