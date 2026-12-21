#!/usr/bin/env bash
# Copyright (C) 2026 Ardhitama
# SPDX-License-Identifier: AGPL-3.0-only
# Additional terms for the SwiftFLAC name and icon: see NOTICE.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="SwiftFLAC"
VERSION="${VERSION:-1.0.2}"
BUILD_DIR="$ROOT/.build/release"
APP_BUNDLE="${APP_OUTPUT:-$ROOT/.build/${APP_NAME}.app}"
ICON_BUNDLE="$ROOT/Resources/${APP_NAME}.icon"

[[ -d "$ICON_BUNDLE" ]] || {
    printf 'build_app: missing Icon Composer bundle at %s (run Tools/generate-app-icon.py)\n' "$ICON_BUNDLE" >&2
    exit 1
}

echo "Building ${APP_NAME} and swift-flac CLI (release)..."
swift build -c release --product SwiftFLACApp --package-path "$ROOT"
swift build -c release --product swift-flac --package-path "$ROOT"

rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Helpers" "$APP_BUNDLE/Contents/Resources"
cp "$BUILD_DIR/SwiftFLACApp" "$APP_BUNDLE/Contents/MacOS/$APP_NAME"
cp "$BUILD_DIR/swift-flac" "$APP_BUNDLE/Contents/Helpers/swift-flac"
chmod +x "$APP_BUNDLE/Contents/MacOS/$APP_NAME" "$APP_BUNDLE/Contents/Helpers/swift-flac"

# Compile Icon Composer .icon bundle into Assets.car (macOS 26+ Liquid Glass)
# and SwiftFLAC.icns (macOS 15 Sequoia fallback). Use an absolute path so
# ibtoold resolves the icon reliably even when other builds run concurrently.
ACTOOL_TMP="$(mktemp -d "${TMPDIR:-/tmp}/swift-flac-actool.XXXXXX")"
cleanup() { rm -rf "$ACTOOL_TMP"; }
trap cleanup EXIT

xcrun actool \
    --compile "$APP_BUNDLE/Contents/Resources" \
    --platform macosx \
    --minimum-deployment-target 15.0 \
    --app-icon "$APP_NAME" \
    --output-partial-info-plist "$ACTOOL_TMP/partial.plist" \
    "$ICON_BUNDLE" >/dev/null

[[ -f "$APP_BUNDLE/Contents/Resources/Assets.car" && -f "$APP_BUNDLE/Contents/Resources/${APP_NAME}.icns" ]] || {
    printf 'build_app: actool did not emit Assets.car and %s.icns\n' "$APP_NAME" >&2
    exit 1
}

cp "$ROOT/LICENSE" "$APP_BUNDLE/Contents/Resources/LICENSE"
[[ ! -f "$ROOT/NOTICE" ]] || cp "$ROOT/NOTICE" "$APP_BUNDLE/Contents/Resources/NOTICE"

cat > "$APP_BUNDLE/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>SwiftFLAC</string>
    <key>CFBundleExecutable</key>
    <string>SwiftFLAC</string>
    <key>CFBundleIconFile</key>
    <string>${APP_NAME}</string>
    <key>CFBundleIconName</key>
    <string>${APP_NAME}</string>
    <key>CFBundleIdentifier</key>
    <string>com.ardhitama.swift-flac</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>SwiftFLAC</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${VERSION}</string>
    <key>CFBundleSupportedPlatforms</key>
    <array>
        <string>MacOSX</string>
    </array>
    <key>CFBundleVersion</key>
    <string>${VERSION}</string>
    <key>LSMinimumSystemVersion</key>
    <string>15.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSHumanReadableCopyright</key>
    <string>Copyright © 2026 Ardhitama. Licensed under AGPL-3.0-only (commercial license available).</string>
    <key>NSRequiresAquaSystemAppearance</key>
    <false/>
    <key>CFBundleDocumentTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeName</key>
            <string>Audio File</string>
            <key>CFBundleTypeRole</key>
            <string>Viewer</string>
            <key>LSItemContentTypes</key>
            <array>
                <string>com.microsoft.waveform-audio</string>
                <string>org.xiph.flac</string>
                <string>public.aiff-audio</string>
                <string>com.apple.coreaudio-format</string>
                <string>public.mpeg-4-audio</string>
            </array>
        </dict>
    </array>
</dict>
</plist>
PLIST

if [[ "${SKIP_SIGN:-0}" == "1" ]]; then
    echo "Built unsigned macOS app bundle: $APP_BUNDLE"
elif [[ -n "${CODESIGN_IDENTITY:-}" ]]; then
    echo "Signing ${APP_NAME}.app inside-out with ${CODESIGN_IDENTITY}..."
    codesign --force --options runtime --timestamp --sign "$CODESIGN_IDENTITY" "$APP_BUNDLE/Contents/Helpers/swift-flac"
    codesign --force --options runtime --timestamp --sign "$CODESIGN_IDENTITY" "$APP_BUNDLE/Contents/MacOS/$APP_NAME"
    codesign --force --deep --options runtime --timestamp --sign "$CODESIGN_IDENTITY" "$APP_BUNDLE"
    codesign --verify --deep --strict "$APP_BUNDLE"
    echo "Built signed macOS app bundle: $APP_BUNDLE"
else
    echo "Signing ${APP_NAME}.app (local ad-hoc with get-task-allow for Instruments)..."
    ENT_PLIST="$ACTOOL_TMP/entitlements.plist"
    cat > "$ENT_PLIST" <<'ENT'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>com.apple.security.get-task-allow</key>
    <true/>
</dict>
</plist>
ENT
    codesign --force --sign - "$APP_BUNDLE/Contents/Helpers/swift-flac" >/dev/null 2>&1 || true
    codesign --force --sign - --entitlements "$ENT_PLIST" "$APP_BUNDLE" >/dev/null 2>&1 || true
    echo "Built native macOS app bundle: $APP_BUNDLE"
fi
