#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
MODULE_CACHE=".build/ModuleCache-$(printf '%s' "$PWD" | shasum -a 256 | cut -c1-12)"
mkdir -p "$MODULE_CACHE"
xcrun swiftc -swift-version 5 -parse-as-library -module-cache-path "$MODULE_CACHE" \
    Sources/Rules.swift Sources/ScanHealth.swift Checks/RulesChecks.swift -o .build/rules-check
.build/rules-check
xcrun swiftc -swift-version 5 -parse-as-library -module-cache-path "$MODULE_CACHE" \
    Sources/Rules.swift Sources/ScanHealth.swift Checks/WorkflowChecks.swift -o .build/workflow-check
.build/workflow-check
xcrun swiftc -swift-version 5 -parse-as-library -target "$(uname -m)-apple-macos15.2" \
    -module-cache-path "$MODULE_CACHE" Sources/Rules.swift Sources/ScanHealth.swift Sources/MuseCards.swift Sources/MuseMainAX.swift Sources/Detector.swift Checks/CaptureChecks.swift \
    -o .build/capture-check
.build/capture-check
xcrun swiftc -swift-version 5 -parse-as-library -module-cache-path "$MODULE_CACHE" \
    Sources/SettingsChange.swift Checks/SettingsChangeChecks.swift -o .build/settings-change-check
.build/settings-change-check
xcrun swiftc -swift-version 5 -parse-as-library -module-cache-path "$MODULE_CACHE" \
    Sources/Rules.swift Sources/ScanHealth.swift Sources/RuntimeLog.swift Checks/CrossSpaceChecks.swift -o .build/cross-space-check
.build/cross-space-check
xcrun swiftc -swift-version 5 -parse-as-library -module-cache-path "$MODULE_CACHE" \
    Sources/Rules.swift Sources/ScanHealth.swift Sources/SettingsChange.swift Sources/RunState.swift Checks/RunStateChecks.swift -o .build/run-state-check
.build/run-state-check
xcrun swiftc -swift-version 5 -parse-as-library -module-cache-path "$MODULE_CACHE" \
    Sources/Rules.swift Sources/ScanHealth.swift Checks/RecoveryChecks.swift -o .build/recovery-check
.build/recovery-check
xcrun swiftc -swift-version 5 -parse-as-library -module-cache-path "$MODULE_CACHE" \
    Sources/Rules.swift Sources/ScanHealth.swift Sources/MuseCards.swift Checks/MuseCardsChecks.swift -o .build/muse-cards-check
.build/muse-cards-check
plutil -lint Resources/Info.plist
if [ -d 'dist/Muse Clicker.app' ]; then
    source ./signing/identity.sh
    load_signing_identity
    verify_app_signature 'dist/Muse Clicker.app'
    xcrun lipo 'dist/Muse Clicker.app/Contents/MacOS/MuseClicker' -verify_arch arm64 x86_64
    plutil -lint 'dist/Muse Clicker.app/Contents/Info.plist'
    unzip -tq dist/Muse-Clicker.zip
    stage="$(mktemp -d "${TMPDIR:-/tmp}/muse-package-check.XXXXXX")"
    trap 'rm -rf "$stage"' EXIT
    ditto -x -k dist/Muse-Clicker.zip "$stage"
    verify_app_signature "$stage/Muse Clicker.app"
    diff -qr 'dist/Muse Clicker.app' "$stage/Muse Clicker.app"
fi
if [ "$#" -gt 0 ]; then
    xcrun swiftc -swift-version 5 -parse-as-library -target "$(uname -m)-apple-macos15.2" \
        -module-cache-path "$MODULE_CACHE" Sources/Rules.swift Sources/ScanHealth.swift Sources/MuseCards.swift Sources/MuseMainAX.swift Sources/Detector.swift Checks/ImageCheck.swift \
        -o .build/image-check
    .build/image-check "$1"
fi
