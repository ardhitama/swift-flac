#!/usr/bin/env bash
# Copyright (C) 2026 Ardhitama
# SPDX-License-Identifier: AGPL-3.0-only
#
# Builds, signs (Developer ID + hardened runtime, optional notarization when
# NOTARY_PROFILE is set), packages, and publishes a SwiftFLAC Homebrew release
# to ardhitama/homebrew-tap (cask + bundled swift-flac CLI).
#
# Usage:
#   VERSION=1.0.0 [NOTARY_PROFILE=<profile>] Tools/release.sh
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

VERSION="${VERSION:-1.0.0}"
SOURCE_REPO="ardhitama/swift-flac"
TAP_REPO="ardhitama/homebrew-tap"
TAP_NAME="ardhitama/tap"
ARCHIVE_NAME="swift-flac-macos.tar.gz"
CHECKSUM_NAME="swift-flac-macos.sha256"
SOURCE_TAG="v${VERSION}"
RELEASE_TAG="swift-flac-v${VERSION}"
SIGNING_IDENTITY="${CODESIGN_IDENTITY:-Developer ID Application: Aloysius Ardhitama (P574MSU5VT)}"
BUNDLE_ID="com.ardhitama.swift-flac"

die() { printf 'release: %s\n' "$*" >&2; exit 1; }

for cmd in brew codesign ditto gh git lipo plutil shasum swift tar xcrun; do
    command -v "$cmd" >/dev/null 2>&1 || die "required command not found: $cmd"
done

[[ "$(git branch --show-current)" == main ]] || die "check out main first"
[[ -z "$(git status --porcelain)" ]] || die "commit or stash working tree changes first"

TAP_DIR="$(brew --repository)/Library/Taps/ardhitama/homebrew-tap"
[[ -d "$TAP_DIR/.git" ]] || die "tap not found at $TAP_DIR; run: brew trust --tap $TAP_NAME && brew tap $TAP_NAME"
git -C "$TAP_DIR" pull --quiet --ff-only origin main || die "could not fast-forward $TAP_DIR"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/swift-flac-release.XXXXXX")"
cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT

echo "==> Building & signing SwiftFLAC ${VERSION} (${BUNDLE_ID})"
VERSION="$VERSION" CODESIGN_IDENTITY="$SIGNING_IDENTITY" "$ROOT/Tools/build_app.sh"
APP="$WORK/SwiftFLAC.app"
ditto "$ROOT/.build/SwiftFLAC.app" "$APP"

codesign --verify --deep --strict "$APP"
[[ "$(plutil -extract CFBundleIdentifier raw "$APP/Contents/Info.plist")" == "$BUNDLE_ID" ]] || die "unexpected bundle ID"
[[ "$(plutil -extract CFBundleShortVersionString raw "$APP/Contents/Info.plist")" == "$VERSION" ]] || die "unexpected version"
lipo "$APP/Contents/MacOS/SwiftFLAC" -verify_arch arm64
lipo "$APP/Contents/Helpers/swift-flac" -verify_arch arm64

if [[ -n "${NOTARY_PROFILE:-}" ]]; then
    echo "==> Notarizing with profile ${NOTARY_PROFILE}"
    ditto -c -k --keepParent "$APP" "$WORK/notary.zip"
    xcrun notarytool submit "$WORK/notary.zip" --keychain-profile "$NOTARY_PROFILE" --wait
    xcrun stapler staple -q "$APP"
    xcrun stapler validate -q "$APP"
fi

echo "==> Packaging ${ARCHIVE_NAME}"
COPYFILE_DISABLE=1 tar -C "$WORK" -czf "$WORK/$ARCHIVE_NAME" SwiftFLAC.app
(cd "$WORK" && shasum -a 256 "$ARCHIVE_NAME" > "$CHECKSUM_NAME")
SHA256="$(awk '{ print $1 }' "$WORK/$CHECKSUM_NAME")"
echo "    SHA-256: $SHA256"

echo "==> Tagging & pushing ${SOURCE_TAG} on ${SOURCE_REPO}"
git tag -f "$SOURCE_TAG" HEAD
git push --force origin "$SOURCE_TAG"

if gh release view "$SOURCE_TAG" --repo "$SOURCE_REPO" >/dev/null 2>&1; then
    gh release upload "$SOURCE_TAG" "$WORK/$ARCHIVE_NAME" "$WORK/$CHECKSUM_NAME" --repo "$SOURCE_REPO" --clobber
else
    gh release create "$SOURCE_TAG" "$WORK/$ARCHIVE_NAME" "$WORK/$CHECKSUM_NAME" \
        --repo "$SOURCE_REPO" \
        --title "SwiftFLAC ${VERSION}" \
        --notes "Strictly lossless RFC 9639 FLAC batch converter app (\`SwiftFLAC.app\`, \`${BUNDLE_ID}\`) and \`swift-flac\` CLI for macOS Apple Silicon. Licensed under AGPLv3 + Dual Commercial."
fi

echo "==> Publishing ${RELEASE_TAG} to ${TAP_REPO}"
if gh release view "$RELEASE_TAG" --repo "$TAP_REPO" >/dev/null 2>&1; then
    gh release upload "$RELEASE_TAG" "$WORK/$ARCHIVE_NAME" "$WORK/$CHECKSUM_NAME" --repo "$TAP_REPO" --clobber
else
    gh release create "$RELEASE_TAG" "$WORK/$ARCHIVE_NAME" "$WORK/$CHECKSUM_NAME" \
        --repo "$TAP_REPO" \
        --title "SwiftFLAC ${VERSION}" \
        --notes "Signed Apple Silicon release archive for \`brew install --cask ardhitama/tap/swift-flac\`."
fi

CASK="$TAP_DIR/Casks/swift-flac.rb"
cat > "$CASK" <<CASK
cask "swift-flac" do
  version "$VERSION"
  sha256 "$SHA256"

  url "https://github.com/$TAP_REPO/releases/download/swift-flac-v#{version}/$ARCHIVE_NAME"
  name "SwiftFLAC"
  desc "Lossless RFC 9639 FLAC batch converter app and CLI for Apple Silicon"
  homepage "https://github.com/$SOURCE_REPO"

  depends_on arch: :arm64
  depends_on macos: :sequoia

  app "SwiftFLAC.app"
  binary "SwiftFLAC.app/Contents/Helpers/swift-flac"

  uninstall quit: "$BUNDLE_ID"

  zap trash: [
    "~/Library/Application Support/SwiftFLAC",
    "~/Library/Preferences/$BUNDLE_ID.plist",
  ]
end
CASK

echo "==> Auditing cask"
brew style "$CASK"
brew audit --cask --strict "$TAP_NAME/swift-flac"

echo "==> Committing & pushing cask to ${TAP_REPO}"
git -C "$TAP_DIR" add Casks/swift-flac.rb
git -C "$TAP_DIR" commit -m "Publish SwiftFLAC v${VERSION}"
git -C "$TAP_DIR" push origin main

echo "Published SwiftFLAC v${VERSION} (${SHA256})"
