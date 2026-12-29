#!/bin/zsh
# Builds a Universal (x86_64 + arm64) macOS Tahoe 26.x DMG installer for Compositor
# without requiring an Apple Developer certificate or Homebrew's create-dmg.
#
# Usage:
#   scripts/build-dmg.sh          # packages existing dist/Compositor.app (or builds it if missing)
#   scripts/build-dmg.sh --build  # forces a fresh Universal Release build before packaging
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP=Compositor
DIST="$PROJECT_DIR/dist"
APP_PATH="$DIST/$APP.app"
DERIVED="/tmp/CompositorDerivedData"
WORK="/tmp/CompositorDMGWork"

FORCE_BUILD=false
if [[ "${1:-}" == "--build" ]]; then
  FORCE_BUILD=true
fi

if [[ "$FORCE_BUILD" == true || ! -d "$APP_PATH" ]]; then
  echo "==> Building Universal Release ($APP.app)"
  xcodebuild \
    -project "$PROJECT_DIR/$APP.xcodeproj" \
    -scheme "$APP" \
    -configuration Release \
    -destination "generic/platform=macOS" \
    -derivedDataPath "$DERIVED" \
    CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="-" DEVELOPMENT_TEAM="" \
    build
  mkdir -p "$DIST"
  rm -rf "$APP_PATH"
  ditto "$DERIVED/Build/Products/Release/$APP.app" "$APP_PATH"
fi

VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP_PATH/Contents/Info.plist")
BUILD=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$APP_PATH/Contents/Info.plist")
DMG="$DIST/$APP-$VERSION-Universal.dmg"
echo "==> Packaging $APP $VERSION ($BUILD) -> $DMG"

codesign --verify --deep --strict "$APP_PATH"
lipo -info "$APP_PATH/Contents/MacOS/$APP"

rm -rf "$WORK" "$DMG"
mkdir -p "$WORK/stage" "$DIST"

# Combine standard and Retina backgrounds into a single HiDPI TIFF when both exist.
BG_FILE=""
LOW="$PROJECT_DIR/scripts/dmg/dmg-bg.jpg"
HIGH="$PROJECT_DIR/scripts/dmg/dmg-bg-retina.jpg"
if [[ -f "$LOW" && -f "$HIGH" ]]; then
  sips -s format png -s dpiWidth 72 -s dpiHeight 72 "$LOW" --out "$WORK/bg.png" >/dev/null
  sips -s format png -s dpiWidth 144 -s dpiHeight 144 "$HIGH" --out "$WORK/bg@2x.png" >/dev/null
  tiffutil -cathidpicheck "$WORK/bg.png" "$WORK/bg@2x.png" -out "$WORK/background.tiff" >/dev/null
  BG_FILE="$WORK/background.tiff"
elif [[ -f "$LOW" ]]; then
  BG_FILE="$LOW"
fi

APP_X=160
APPLICATIONS_X=440
ICON_Y=180

if command -v create-dmg >/dev/null 2>&1; then
  ditto "$APP_PATH" "$WORK/stage/$APP.app"
  background=()
  [[ -n "$BG_FILE" ]] && background=(--background "$BG_FILE")
  create-dmg \
    --volname "$APP" \
    --window-pos 200 120 --window-size 600 380 \
    --icon-size 128 --text-size 13 \
    --icon "$APP.app" "$APP_X" "$ICON_Y" --hide-extension "$APP.app" \
    --app-drop-link "$APPLICATIONS_X" "$ICON_Y" \
    "${background[@]}" \
    "$DMG" "$WORK/stage"
else
  # Native macOS fallback using hdiutil + Finder AppleScript.
  ditto "$APP_PATH" "$WORK/stage/$APP.app"
  ln -s /Applications "$WORK/stage/Applications"
  if [[ -n "$BG_FILE" ]]; then
    mkdir -p "$WORK/stage/.background"
    cp "$BG_FILE" "$WORK/stage/.background/$(basename "$BG_FILE")"
  fi

  RW_DMG="$WORK/$APP-rw.dmg"
  SIZE_MB=$(du -sm "$WORK/stage" | awk '{print $1 + 40}')
  hdiutil create \
    -srcfolder "$WORK/stage" \
    -volname "$APP" \
    -fs HFS+ \
    -fsargs "-c c=64,a=16,e=16" \
    -format UDRW \
    -size "${SIZE_MB}m" \
    "$RW_DMG" >/dev/null

  ATTACH_OUT=$(hdiutil attach -readwrite -noverify -noautoopen "$RW_DMG")
  DEVICE=$(print -r -- "$ATTACH_OUT" | awk '/^\/dev\// {print $1; exit}')
  MOUNT_DIR=$(print -r -- "$ATTACH_OUT" | awk -F'\t' '/\/Volumes\// {print $NF; exit}')
  VOLUME_NAME=$(basename "$MOUNT_DIR")

  cleanup() {
    if [[ -n "${DEVICE:-}" ]]; then
      hdiutil detach "$DEVICE" -quiet 2>/dev/null || hdiutil detach "$DEVICE" -force -quiet 2>/dev/null || true
    fi
  }
  trap cleanup EXIT

  BG_NAME=""
  [[ -n "$BG_FILE" ]] && BG_NAME=$(basename "$BG_FILE")

  # Configure Finder window layout (best effort when a GUI session with Automation access is available).
  if osascript <<EOF 2>/dev/null
with timeout of 15 seconds
tell application "Finder"
  tell disk "$VOLUME_NAME"
    open
    set current view of container window to icon view
    set toolbar visible of container window to false
    set statusbar visible of container window to false
    set the bounds of container window to {200, 120, 800, 500}
    set viewOptions to the icon view options of container window
    set arrangement of viewOptions to not arranged
    set icon size of viewOptions to 128
    set text size of viewOptions to 13
    if "$BG_NAME" is not "" then
      set background picture of viewOptions to file ".background:$BG_NAME"
    end if
    set position of item "$APP.app" of container window to {$APP_X, $ICON_Y}
    set position of item "Applications" of container window to {$APPLICATIONS_X, $ICON_Y}
    set extension hidden of item "$APP.app" to true
    close
    open
    update without registering applications
    delay 2
    close
  end tell
end tell
end timeout
EOF
  then
    echo "==> Applied Finder DMG layout"
  else
    echo "==> Warning: skipped Finder visual layout (non-interactive session)"
  fi

  chmod -Rf go-w "$MOUNT_DIR" 2>/dev/null || true
  sync
  sleep 1
  hdiutil detach "$DEVICE" -quiet
  DEVICE=""

  echo "==> Compressing final read-only DMG"
  hdiutil convert "$RW_DMG" -format UDZO -imagekey zlib-level=9 -o "$DMG" >/dev/null
fi

hdiutil verify "$DMG" >/dev/null
rm -rf "$WORK"

SIZE=$(du -h "$DMG" | awk '{print $1}')
SHA=$(shasum -a 256 "$DMG" | awk '{print $1}')
echo "==> Done: $DMG ($SIZE)"
echo "==> SHA-256: $SHA"
