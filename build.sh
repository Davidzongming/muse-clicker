#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
TASK_ROOT="$PWD"
BUILD_DIR="$TASK_ROOT/.build"
APP_DIR="$TASK_ROOT/dist/Muse Clicker.app"
ZIP_PATH="$TASK_ROOT/dist/Muse-Clicker.zip"
source "$TASK_ROOT/signing/identity.sh"
load_signing_identity
# Clang's cached PCH files contain absolute paths; a moved project needs a new cache namespace.
MODULE_CACHE="$BUILD_DIR/ModuleCache-$(printf '%s' "$TASK_ROOT" | shasum -a 256 | cut -c1-12)"
mkdir -p "$MODULE_CACHE" "$TASK_ROOT/dist"
stage="$(mktemp -d "$BUILD_DIR/package.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
staged_app="$stage/Muse Clicker.app"
mkdir -p "$staged_app/Contents/MacOS" "$staged_app/Contents/Resources"
SDK_PATH="$(xcrun --sdk macosx --show-sdk-path)"
# Both slices use only system frameworks; the installed app needs no Xcode or package manager.
for ARCH in arm64 x86_64; do
    xcrun swiftc -swift-version 5 -O -parse-as-library -D MUSE_MAIN_RELEASE \
        -sdk "$SDK_PATH" -target "$ARCH-apple-macos15.2" \
        -module-cache-path "$MODULE_CACHE" \
        Sources/Rules.swift Sources/ScanHealth.swift Sources/Detector.swift Sources/MuseCards.swift Sources/MuseMainAX.swift Sources/SettingsChange.swift Sources/RunState.swift Sources/RuntimeLog.swift Sources/App.swift \
        -o "$BUILD_DIR/MuseClicker-$ARCH"
done
xcrun lipo -create "$BUILD_DIR/MuseClicker-arm64" "$BUILD_DIR/MuseClicker-x86_64" \
    -output "$staged_app/Contents/MacOS/MuseClicker"
cp Resources/Info.plist "$staged_app/Contents/Info.plist"
cp Resources/AppIcon.icns "$staged_app/Contents/Resources/AppIcon.icns"
codesign --force --sign "$SIGNING_IDENTITY" --keychain "$LOGIN_KEYCHAIN" --identifier "$SIGNING_BUNDLE_ID" \
    --timestamp=none --requirements "=designated => $SIGNING_REQUIREMENT" "$staged_app"
verify_app_signature "$staged_app"
ditto -c -k --keepParent "$staged_app" "$stage/Muse-Clicker.zip"

# Leave the published app alone until its replacement has signed and verified successfully.
if [[ -e "$APP_DIR" ]]; then mv "$APP_DIR" "$stage/Previous.app"; fi
if ! mv "$staged_app" "$APP_DIR"; then
    if [[ -e "$stage/Previous.app" ]]; then mv "$stage/Previous.app" "$APP_DIR"; fi
    exit 1
fi
mv -f "$stage/Muse-Clicker.zip" "$ZIP_PATH"
echo "Built: $APP_DIR"
