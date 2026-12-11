#!/bin/bash
# Builds DualCommander.app (release) into ./build and ad-hoc signs it.
set -euo pipefail
cd "$(dirname "$0")/.."

APP=build/DualCommander.app
# ARCH=arm64 or ARCH=x86_64 builds for that CPU only (release downloads); unset = this Mac.
ARCH_FLAGS=()
if [[ -n "${ARCH:-}" ]]; then ARCH_FLAGS=(--arch "$ARCH"); fi
swift build -c release ${ARCH_FLAGS[@]+"${ARCH_FLAGS[@]}"}
BIN="$(swift build -c release ${ARCH_FLAGS[@]+"${ARCH_FLAGS[@]}"} --show-bin-path)/DualCommander"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/DualCommander"
# UI translations (FEAT-10): English is the development language, Spanish ships as es.lproj.
cp -R Localization/*.lproj "$APP/Contents/Resources/"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleLocalizations</key><array><string>en</string><string>es</string></array>
  <key>CFBundleName</key><string>Dual Commander</string>
  <key>CFBundleDisplayName</key><string>Dual Commander</string>
  <key>CFBundleIdentifier</key><string>local.dualcommander</string>
  <key>CFBundleExecutable</key><string>DualCommander</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>UTExportedTypeDeclarations</key>
  <array>
    <dict>
      <key>UTTypeIdentifier</key><string>local.dualcommander.pane-item</string>
      <key>UTTypeDescription</key><string>Dual Commander pane item</string>
      <key>UTTypeConformsTo</key><array><string>public.data</string></array>
    </dict>
  </array>
</dict>
</plist>
PLIST

# Hardened runtime; ad-hoc by default, or a stable identity via SIGN_IDENTITY
# so Keychain ACLs survive rebuilds.
codesign --force --options runtime --sign "${SIGN_IDENTITY:--}" "$APP" >/dev/null
echo "Built $APP"
