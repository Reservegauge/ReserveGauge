#!/bin/bash
# Build ReserveGauge and assemble a runnable .app bundle.
# Usage: ./build-app.sh [debug|release]   (default: debug)
set -euo pipefail

CONFIG="${1:-debug}"
case "$CONFIG" in
  debug|release) ;;
  *) echo "Usage: ./build-app.sh [debug|release]" >&2; exit 2 ;;
esac
APP_NAME="ReserveGauge"
APP_DISPLAY_NAME="ReserveGauge Source"
BUNDLE_ID="com.reservegauge.source"

cd "$(dirname "$0")"

VERSION="$(cat VERSION)"
BUILD_NUMBER="$(git rev-list --count HEAD 2>/dev/null || echo 1)"

# Release builds are universal so Intel Macs can run the shipped DMG. Debug stays
# native-only: a second slice roughly doubles build time for no local benefit.
BUILD_FLAGS=(--force-resolved-versions -c "$CONFIG")
if [ "$CONFIG" = "release" ]; then
  BUILD_FLAGS+=(--arch arm64 --arch x86_64)
fi
if [ -n "${RG_BUILD_SCRATCH_PATH:-}" ]; then
  BUILD_FLAGS+=(--scratch-path "$RG_BUILD_SCRATCH_PATH")
fi

echo "Building ($CONFIG)..."
swift build "${BUILD_FLAGS[@]}"

BIN_DIR="$(swift build "${BUILD_FLAGS[@]}" --show-bin-path)"
APP_DIR="build/${APP_DISPLAY_NAME}.app"
MACOS_DIR="${APP_DIR}/Contents/MacOS"
RES_DIR="${APP_DIR}/Contents/Resources"

rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR" "$RES_DIR"

# Executable
cp "${BIN_DIR}/${APP_NAME}" "${MACOS_DIR}/${APP_NAME}"

# Sparkle auto-update framework: embed in Contents/Frameworks and point the
# binary's rpath there (it links @rpath/Sparkle.framework, but the default
# rpath is @loader_path = MacOS/).
if [ -d "${BIN_DIR}/Sparkle.framework" ]; then
  FW_DIR="${APP_DIR}/Contents/Frameworks"
  mkdir -p "$FW_DIR"
  cp -R "${BIN_DIR}/Sparkle.framework" "${FW_DIR}/"
  install_name_tool -add_rpath "@executable_path/../Frameworks" "${MACOS_DIR}/${APP_NAME}" 2>/dev/null || true
fi

# SPM resource bundle (needed for Bundle.module — the Claude bridge script).
# Bundle.module resolves the resource bundle in Contents/Resources.
RES_BUNDLE="${BIN_DIR}/${APP_NAME}_${APP_NAME}.bundle"
if [ -d "$RES_BUNDLE" ]; then
  # Resources only — a bundle inside MacOS/ breaks codesign/notarization.
  cp -R "$RES_BUNDLE" "${RES_DIR}/"
fi

# Bundle the project icon and the licence notices.
[ -f Resources/AppIcon.icns ] || ./make-icon.sh
cp Resources/AppIcon.icns "${RES_DIR}/AppIcon.icns"
cp LICENSE NOTICE "${RES_DIR}/"
cp -R LICENSES "${RES_DIR}/"

# Claude bridge script as a plain resource (read via Bundle.main at runtime).
cp "Sources/${APP_NAME}/Scripts/reservegauge-claude-statusline-bridge.py" "${RES_DIR}/"

# Activity helper scripts (read via Bundle.main at runtime).
cp "Sources/${APP_NAME}/Scripts/reservegauge-activity.py" "${RES_DIR}/"
cp "Sources/${APP_NAME}/Scripts/reservegauge-codex-notify.py" "${RES_DIR}/"

# Info.plist — LSUIElement hides the Dock icon (menu bar only).
cat > "${APP_DIR}/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>${APP_DISPLAY_NAME}</string>
    <key>CFBundleDisplayName</key><string>${APP_DISPLAY_NAME}</string>
    <key>CFBundleIdentifier</key><string>${BUNDLE_ID}</string>
    <key>CFBundleExecutable</key><string>${APP_NAME}</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>${VERSION}</string>
    <key>CFBundleVersion</key><string>${BUILD_NUMBER}</string>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
    <key>LSUIElement</key><true/>
    <key>LSAppNapIsDisabled</key><true/>
    <key>NSHumanReadableCopyright</key><string>Copyright 2026 Studea Limited</string>
</dict>
</plist>
PLIST

# Ad-hoc codesign so notifications + launch behave on modern macOS.
codesign --force --deep --sign - "$APP_DIR"
codesign --verify --deep --strict "$APP_DIR"

echo "Built ${APP_DIR}"
echo "Run with: open \"${APP_DIR}\""
