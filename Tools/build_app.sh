#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="SwiftFLAC"
VERSION="${VERSION:-1.0.0}"
BUILD_DIR="$ROOT/.build/release"
APP_BUNDLE="$ROOT/.build/${APP_NAME}.app"

echo "Building ${APP_NAME} and swift-flac CLI (release)..."
swift build -c release --product SwiftFLACApp --package-path "$ROOT"
swift build -c release --product swift-flac --package-path "$ROOT"

rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Helpers" "$APP_BUNDLE/Contents/Resources"
cp "$BUILD_DIR/SwiftFLACApp" "$APP_BUNDLE/Contents/MacOS/$APP_NAME"
cp "$BUILD_DIR/swift-flac" "$APP_BUNDLE/Contents/Helpers/swift-flac"
chmod +x "$APP_BUNDLE/Contents/MacOS/$APP_NAME" "$APP_BUNDLE/Contents/Helpers/swift-flac"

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
    <key>CFBundleVersion</key>
    <string>${VERSION}</string>
    <key>LSMinimumSystemVersion</key>
    <string>15.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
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

if [[ -n "${CODESIGN_IDENTITY:-}" ]]; then
    echo "Signing ${APP_NAME}.app inside-out with ${CODESIGN_IDENTITY}..."
    codesign --force --options runtime --timestamp --sign "$CODESIGN_IDENTITY" "$APP_BUNDLE/Contents/Helpers/swift-flac"
    codesign --force --options runtime --timestamp --sign "$CODESIGN_IDENTITY" "$APP_BUNDLE/Contents/MacOS/$APP_NAME"
    codesign --force --deep --options runtime --timestamp --sign "$CODESIGN_IDENTITY" "$APP_BUNDLE"
    codesign --verify --deep --strict "$APP_BUNDLE"
else
    echo "Signing ${APP_NAME}.app (local ad-hoc with get-task-allow for Instruments)..."
    ENT_PLIST="$(mktemp)"
    trap 'rm -f "$ENT_PLIST"' EXIT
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
fi

echo "Built native macOS app bundle: $APP_BUNDLE"
