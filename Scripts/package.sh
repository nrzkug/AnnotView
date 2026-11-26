#!/usr/bin/env bash
# Build, package, sign, and install AnnotView.app from a single source of truth.
#
#   ./Scripts/package.sh          # build + stage in dist/ + install to /Applications + launch
#   ./Scripts/package.sh --stage  # build + stage in dist/ only (no install/launch)
#
# Sources of truth:
#   - Swift sources        Sources/AnnotView
#   - App shell assets     AppBundle/Info.plist, AppBundle/AnnotView.icon (or AnnotView.icns)
set -euo pipefail

APP_NAME="AnnotView"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

if [[ -z "${DEVELOPER_DIR:-}" ]] && ! xcrun --find actool >/dev/null 2>&1; then
  if [[ -d "/Applications/Xcode.app/Contents/Developer" ]]; then
    export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
  fi
fi

STAGE_ONLY=0
if [[ "${1:-}" == "--stage" ]]; then STAGE_ONLY=1; fi

STAGING="$ROOT/dist/$APP_NAME.app"
DEST="/Applications/$APP_NAME.app"

echo "==> Building release binary"
swift build -c release --product "$APP_NAME"

BIN_DIR="$(swift build -c release --show-bin-path)"

echo "==> Assembling $STAGING"
rm -rf "$STAGING"
mkdir -p "$STAGING/Contents/MacOS" "$STAGING/Contents/Resources" "$STAGING/Contents/Frameworks"
cp "$BIN_DIR/$APP_NAME" "$STAGING/Contents/MacOS/$APP_NAME"
cp -R "$BIN_DIR/AnnotView_AnnotView.bundle" "$STAGING/Contents/Resources/"
cp "AppBundle/Info.plist" "$STAGING/Contents/Info.plist"
if [[ -d "AppBundle/$APP_NAME.icon" ]] && xcrun --find actool >/dev/null 2>&1; then
  echo "==> Compiling AppBundle/$APP_NAME.icon"
  xcrun actool "AppBundle/$APP_NAME.icon" \
    --compile "$STAGING/Contents/Resources" \
    --output-format human-readable-text \
    --notices --warnings --errors \
    --output-partial-info-plist "$STAGING/Contents/Resources/.icon-partial.plist" \
    --app-icon "$APP_NAME" \
    --include-all-app-icons \
    --enable-on-demand-resources NO \
    --development-region en \
    --target-device mac \
    --minimum-deployment-target 26.0 \
    --platform macosx
  rm -f "$STAGING/Contents/Resources/.icon-partial.plist"
elif [[ -f "AppBundle/$APP_NAME.icns" ]]; then
  cp "AppBundle/$APP_NAME.icns" "$STAGING/Contents/Resources/$APP_NAME.icns"
else
  cp "AppBundle/AppIcon.png" "$STAGING/Contents/Resources/$APP_NAME.png"
fi

# SwiftPM keeps Sparkle alongside the executable. Copy its complete framework
# (including the relaunch helper) into the app bundle before signing.
if [[ -d "$BIN_DIR/Sparkle.framework" ]]; then
  cp -R "$BIN_DIR/Sparkle.framework" "$STAGING/Contents/Frameworks/Sparkle.framework"
fi

echo "==> Signing (ad hoc)"
if [[ -d "$STAGING/Contents/Frameworks/Sparkle.framework" ]]; then
  codesign --force --sign - --timestamp=none "$STAGING/Contents/Frameworks/Sparkle.framework"
fi
codesign --force --sign - --timestamp=none "$STAGING"

if [[ "$STAGE_ONLY" -eq 1 ]]; then
  echo "Staged: $STAGING"
  exit 0
fi

echo "==> Installing to $DEST"
pkill -f "$APP_NAME.app" 2>/dev/null || true
sleep 0.5
rm -rf "$DEST"
cp -R "$STAGING" "$DEST"
codesign --force --sign - --timestamp=none "$DEST"

echo "==> Launching"
open "$DEST"
echo "Done: $DEST"
