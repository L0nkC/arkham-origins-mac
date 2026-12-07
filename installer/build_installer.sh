#!/bin/bash
# Builds "Arkham Origins Installer.app" from this folder and ../engine.   usage: build_installer.sh <out dir>
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; ENGINE="$HERE/../engine"; OUT="${1:-$HERE/../build}"
APP="$OUT/Arkham Origins Installer.app"; TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
xcrun clang -fobjc-arc -O2 -Wall -mmacosx-version-min=14.0 -arch arm64 -framework AppKit -framework UniformTypeIdentifiers \
  "$HERE/Installer.m" -o "$APP/Contents/MacOS/ArkhamOriginsInstaller"
# icon
xcrun clang -fobjc-arc -framework AppKit "$HERE/make_installer_icon.m" -o "$TMP/mkicon"; "$TMP/mkicon" "$TMP/icon.png"
mkdir "$TMP/icon.iconset"
for s in 16 32 128 256 512; do
  sips -z $s $s "$TMP/icon.png" --out "$TMP/icon.iconset/icon_${s}x${s}.png" >/dev/null
  sips -z $((s*2)) $((s*2)) "$TMP/icon.png" --out "$TMP/icon.iconset/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$TMP/icon.iconset" -o "$APP/Contents/Resources/AppIcon.icns"
# the build scripts and engine sources the installer runs
rsync -a --exclude '__pycache__' --exclude '.DS_Store' "$ENGINE/" "$APP/Contents/Resources/engine/"
cp "$HERE/../LICENSE" "$HERE/../NOTICE.md" "$APP/Contents/Resources/"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>ArkhamOriginsInstaller</string>
  <key>CFBundleIdentifier</key><string>dev.arkhamoriginsmac.installer</string>
  <key>CFBundleName</key><string>Arkham Origins Installer</string>
  <key>CFBundleDisplayName</key><string>Arkham Origins Installer</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>2.1.1</string>
  <key>CFBundleVersion</key><string>11</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSArchitecturePriority</key><array><string>arm64</string></array>
  <key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
printf 'APPL????' > "$APP/Contents/PkgInfo"
codesign --force --deep --sign - "$APP"
echo "$APP"
