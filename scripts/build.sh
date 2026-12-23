#!/bin/bash
# Builds, signs and stages SteadyOLED.app in build/stage.
#
#   scripts/build.sh                      build only
#   scripts/build.sh --install            also install to /Applications
#   scripts/build.sh --install --launch   also start it
#
# No sudo. It never resets privacy permissions.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
NAME="SteadyOLED"
BUNDLE_ID="com.thealexyao.steadyoled"
VERSION="1.0.0"
BUILD_NUMBER="1"
STAGE="$ROOT/build/stage"
APP="$STAGE/$NAME.app"
DEST="/Applications/$NAME.app"

INSTALL=0
LAUNCH=0
for argument in "$@"; do
  case "$argument" in
    --install) INSTALL=1 ;;
    --launch) LAUNCH=1 ;;
    *) echo "Unknown option: $argument" >&2; exit 2 ;;
  esac
done

echo "Compiling"
swift build -c release --package-path "$ROOT" --product "$NAME"
BINARY="$(swift build -c release --package-path "$ROOT" --show-bin-path)/$NAME"

echo "Staging"
rm -rf "$STAGE"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BINARY" "$APP/Contents/MacOS/$NAME"
cp "$ROOT/LICENSE" "$APP/Contents/Resources/LICENSE"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key><string>en</string>
    <key>CFBundleDisplayName</key><string>$NAME</string>
    <key>CFBundleExecutable</key><string>$NAME</string>
    <key>CFBundleIconFile</key><string>$NAME</string>
    <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
    <key>CFBundleName</key><string>$NAME</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleVersion</key><string>$BUILD_NUMBER</string>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSHumanReadableCopyright</key><string>MIT License. Derived in part from SteadyDim by pjc-dev.</string>
</dict>
</plist>
PLIST
plutil -lint -s "$APP/Contents/Info.plist"

"$BINARY" --render-icon "$STAGE/$NAME.iconset"
iconutil -c icns "$STAGE/$NAME.iconset" -o "$APP/Contents/Resources/$NAME.icns"
rm -rf "$STAGE/$NAME.iconset"

echo "Signing (ad hoc)"
codesign --force -s - "$APP"
codesign --verify --strict "$APP"
echo "Built $APP"

if [ "$INSTALL" = 1 ]; then
  if pgrep -x "$NAME" >/dev/null; then
    # SIGTERM makes the running copy restore the display before it exits. Never use -9 here.
    echo "Stopping the running copy"
    pkill -TERM -x "$NAME" || true
    for _ in $(seq 1 50); do
      pgrep -x "$NAME" >/dev/null || break
      sleep 0.2
    done
    if pgrep -x "$NAME" >/dev/null; then
      echo "$NAME is still running. Quit it from the menu bar, then try again." >&2
      exit 1
    fi
  fi
  rm -rf "$DEST"
  ditto "$APP" "$DEST"
  echo "Installed $DEST"
  echo "If brightness keys stop working after an update, remove and re-add SteadyOLED under"
  echo "System Settings > Privacy & Security > Accessibility. Ad hoc signatures change on every build."
fi

if [ "$LAUNCH" = 1 ]; then
  if [ "$INSTALL" = 1 ]; then open "$DEST"; else open "$APP"; fi
fi
