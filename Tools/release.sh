#!/usr/bin/env bash
# Copyright (C) 2026 Ardhitama
# SPDX-License-Identifier: AGPL-3.0-only
# Additional terms for the SwiftFLAC name and icon: see NOTICE.
#
# Builds, signs, notarizes, staples, verifies, and publishes a SwiftFLAC
# release and its Homebrew cask (modeled on FanMac's scripts/release.sh).
#
# Usage:
#   VERSION=1.0.1 [NOTARY_PROFILE=cleven-notary] Tools/release.sh
#
# Commit VERSION's CHANGELOG.md section on main first: this script adds no
# commits to the source repository. It:
#   1. builds an Apple Silicon Release bundle (with compiled Icon Composer
#      Assets.car + SwiftFLAC.icns), signs it inside-out with Developer ID +
#      hardened runtime, notarizes and staples it, and checks the archive;
#   2. writes and audits Casks/swift-flac.rb, uploads swift-flac-macos.tar.gz
#      and its checksum to a draft release swift-flac-v<version> in
#      ardhitama/homebrew-tap, and checks the uploaded copy byte-for-byte;
#   3. pushes main and tag v<version> to ardhitama/swift-flac (and publishes
#      matching assets on the source repo's GitHub Release);
#   4. publishes the tap release, waits for release-attestation.yml, and
#      verifies the archive's GitHub build-provenance attestation;
#   5. commits and pushes Casks/swift-flac.rb to ardhitama/homebrew-tap.
set -euo pipefail

SOURCE_REPO="ardhitama/swift-flac"
TAP_REPO="ardhitama/homebrew-tap"
TAP_NAME="ardhitama/tap"
ARCHIVE_NAME="swift-flac-macos.tar.gz"
CHECKSUM_NAME="swift-flac-macos.sha256"
BUNDLE_ID="com.ardhitama.swift-flac"
NOTARY_PROFILE="${NOTARY_PROFILE:-cleven-notary}"
SIGNING_IDENTITY="${CODESIGN_IDENTITY:-Developer ID Application: Aloysius Ardhitama (P574MSU5VT)}"
NESTED_CODE=(Contents/Helpers/swift-flac)
EXECUTABLES=(Contents/MacOS/SwiftFLAC "${NESTED_CODE[@]}")
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

die() {
    printf 'release: %s\n' "$*" >&2
    exit 1
}

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

[[ -n "${NOTARY_PROFILE:-}" ]] || \
    die "set NOTARY_PROFILE to a notarytool keychain profile (see xcrun notarytool store-credentials)"
for cmd in brew codesign ditto gh git lipo plutil python3 shasum spctl swift tar xcrun; do
    command -v "$cmd" >/dev/null 2>&1 || die "required command not found: $cmd"
done

# --- Preflight: nothing public changes before the draft release.

[[ "$(git branch --show-current)" == main ]] || die "check out main first"
[[ -z "$(git status --porcelain)" ]] || die "commit or stash the working tree's changes first"

VERSION="${VERSION:-$(sed -n 's/^## \[\([0-9][0-9.]*\)\].*/\1/p' CHANGELOG.md | head -n 1)}"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || \
    die "VERSION must be MAJOR.MINOR.PATCH (pass VERSION=... or add ## [x.y.z] to CHANGELOG.md)"
grep -q "^## \[$VERSION\]" CHANGELOG.md || die "CHANGELOG.md has no section for $VERSION"

SOURCE_TAG="v$VERSION"
RELEASE_TAG="swift-flac-v$VERSION"

git fetch --quiet origin
if git rev-parse --verify --quiet refs/remotes/origin/main >/dev/null; then
    git merge-base --is-ancestor origin/main HEAD || die "main has diverged from origin/main; reconcile it first"
fi

LOCAL_TAG_COMMIT="$(git rev-parse --verify --quiet "refs/tags/$SOURCE_TAG^{commit}" || true)"
REMOTE_TAG_COMMIT="$(git ls-remote --tags origin | awk -v tag="refs/tags/$SOURCE_TAG" '
    $2 == tag "^{}" { peeled = $1 } $2 == tag { named = $1 }
    END { print (peeled != "" ? peeled : named) }')"

RELEASE_STATE="$(gh release list --repo "$TAP_REPO" --limit 200 --json tagName,isDraft --jq "
    map(select(.tagName == \"$RELEASE_TAG\"))
    | if length == 0 then \"none\" elif .[0].isDraft then \"draft\" else \"published\" end")"

if [[ "$RELEASE_STATE" == published ]]; then
    [[ -n "$REMOTE_TAG_COMMIT" ]] || \
        die "$RELEASE_TAG is published, but $SOURCE_REPO has no tag $SOURCE_TAG; push it, then run this again"
else
    HEAD_COMMIT="$(git rev-parse HEAD)"
    for tag_commit in "$LOCAL_TAG_COMMIT" "$REMOTE_TAG_COMMIT"; do
        [[ -z "$tag_commit" || "$tag_commit" == "$HEAD_COMMIT" ]] || \
            die "tag $SOURCE_TAG names ${tag_commit:0:7}, not HEAD; bump VERSION, or delete the tag if $VERSION never shipped"
    done
fi

TAP_DIR="$(brew --repository)/Library/Taps/ardhitama/homebrew-tap"
[[ -d "$TAP_DIR/.git" ]] || die "the tap is not installed; run: brew trust --tap $TAP_NAME && brew tap $TAP_NAME"
[[ "$(git -C "$TAP_DIR" branch --show-current)" == main ]] || die "the tap checkout must be on main: $TAP_DIR"
[[ -z "$(git -C "$TAP_DIR" status --porcelain)" ]] || die "the tap checkout has uncommitted changes: $TAP_DIR"
git -C "$TAP_DIR" pull --quiet --ff-only origin main || die "could not bring the tap checkout up to date: $TAP_DIR"
[[ "$(gh api "repos/$TAP_REPO/actions/workflows/release-attestation.yml" --jq .state)" == active ]] || \
    die "the release attestation workflow in $TAP_REPO is not active"

if [[ "$RELEASE_STATE" == draft ]]; then
    printf '==> Deleting the draft release %s left by an earlier run\n' "$RELEASE_TAG"
    gh release delete "$RELEASE_TAG" --repo "$TAP_REPO" --yes
    RELEASE_STATE=none
fi
if [[ "$RELEASE_STATE" == none ]] && \
    git ls-remote --exit-code --tags "https://github.com/$TAP_REPO.git" "refs/tags/$RELEASE_TAG" >/dev/null 2>&1; then
    printf '==> Deleting the tag %s left by an earlier run\n' "$RELEASE_TAG"
    git -C "$TAP_DIR" push --quiet origin ":refs/tags/$RELEASE_TAG"
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/swift-flac-release.XXXXXX")"
CASK="$TAP_DIR/Casks/swift-flac.rb"
CASK_PUBLISHED=0
cleanup() {
    if [[ -d "$WORK" ]]; then
        find "$WORK" -type d -name SwiftFLAC.app -prune -exec "$LSREGISTER" -u {} \; 2>/dev/null || true
    fi
    rm -rf "$WORK"
    if [[ "$CASK_PUBLISHED" == 0 && -n "$(git -C "$TAP_DIR" status --porcelain -- Casks/swift-flac.rb)" ]]; then
        if git -C "$TAP_DIR" ls-files --error-unmatch Casks/swift-flac.rb >/dev/null 2>&1; then
            git -C "$TAP_DIR" checkout -- Casks/swift-flac.rb
        else
            rm -f "$CASK"
        fi
    fi
}
trap cleanup EXIT

# Checks an archive as a user receives it: one app, signed with Developer ID
# and the hardened runtime, notarized, stapled, Gatekeeper-accepted, arm64,
# proper bundle ID, icon resources, and version.
verify_archive() {
    local archive="$1"
    local directory="$2"
    local app="$directory/SwiftFLAC.app"
    local path details
    mkdir -p "$directory"
    tar -xzf "$archive" -C "$directory"
    [[ "$(ls -A "$directory")" == SwiftFLAC.app ]] || die "$archive must hold only SwiftFLAC.app"
    codesign --verify --deep --strict "$app" || die "$archive: the app's signature is invalid"
    xcrun stapler validate -q "$app" || die "$archive: the app has no stapled notarization ticket"
    spctl --assess --type execute "$app" || die "$archive: Gatekeeper rejects the app"
    for path in "${EXECUTABLES[@]}"; do
        lipo "$app/$path" -verify_arch arm64 || die "$archive: $path has no arm64 slice"
        details="$(codesign --display --verbose=2 "$app/$path" 2>&1)"
        grep -q '^Authority=Developer ID Application:' <<<"$details" || \
            die "$archive: $path is not signed with Developer ID"
        grep -q '^CodeDirectory .*flags=.*runtime' <<<"$details" || \
            die "$archive: $path lacks the hardened runtime"
    done
    [[ "$(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist")" == "$BUNDLE_ID" ]] || \
        die "$archive: unexpected bundle ID"
    [[ "$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")" == "$VERSION" ]] || \
        die "$archive: the app's version is not $VERSION"
    [[ "$(plutil -extract CFBundleIconName raw "$app/Contents/Info.plist")" == "SwiftFLAC" ]] || \
        die "$archive: missing CFBundleIconName"
    [[ "$(plutil -extract CFBundleIconFile raw "$app/Contents/Info.plist")" == "SwiftFLAC" ]] || \
        die "$archive: missing CFBundleIconFile"
    [[ -f "$app/Contents/Resources/Assets.car" && -f "$app/Contents/Resources/SwiftFLAC.icns" ]] || \
        die "$archive: missing compiled icon resources (Assets.car / SwiftFLAC.icns)"
}

notarize_app() {
    local zip_path="$1"
    local submit_json="$WORK/notary-submit.json"
    local submit_log="$WORK/notary-upload.log"
    local result_json="$WORK/notary-result.json"
    local wait_log="$WORK/notary-wait.log"
    local notary_id status retry_delay=5 attempt=0 wait_rc=0

    # Split upload and wait (as Cleven's notarize-release-app.sh does) so a
    # transient timeout while polling never triggers a duplicate upload.
    if ! xcrun notarytool submit "$zip_path" \
        --keychain-profile "$NOTARY_PROFILE" \
        --no-s3-acceleration \
        --no-wait \
        --output-format json \
        --verbose > "$submit_json" 2> "$submit_log"; then
        tail -n 30 "$submit_log" >&2 || true
        die "Apple notarization upload failed"
    fi

    notary_id="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get("id",""))' "$submit_json")"
    [[ -n "$notary_id" ]] || die "notarytool upload omitted submission ID"
    printf '    Submission ID: %s\n' "$notary_id"

    while true; do
        attempt=$((attempt + 1))
        wait_rc=0
        if xcrun notarytool wait "$notary_id" \
            --keychain-profile "$NOTARY_PROFILE" \
            --output-format json > "$result_json" 2> "$wait_log.attempt"; then
            cat "$wait_log.attempt" >> "$wait_log"
            break
        else
            wait_rc=$?
            cat "$wait_log.attempt" >> "$wait_log"
        fi
        if grep -Eq 'HTTPClientError\.(connectTimeout|readTimeout|deadlineExceeded|remoteConnectionClosed)|NSURLErrorDomain.*Code=(-1001|-1003|-1004|-1005|-1006|-1009)' "$wait_log.attempt"; then
            printf '    Transient connection failure while waiting (attempt %d); retrying in %ds...\n' "$attempt" "$retry_delay" >&2
            sleep "$retry_delay"
            (( retry_delay < 60 )) && retry_delay=$((retry_delay * 2))
            (( retry_delay > 60 )) && retry_delay=60
            continue
        fi
        tail -n 30 "$wait_log.attempt" >&2 || true
        die "notarytool wait failed for submission $notary_id (exit $wait_rc)"
    done

    status="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get("status",""))' "$result_json")"
    if [[ "$status" != "Accepted" ]]; then
        cat "$result_json" >&2 || true
        xcrun notarytool log "$notary_id" --keychain-profile "$NOTARY_PROFILE" >&2 || true
        die "Apple did not accept the notarization (status: ${status:-none})"
    fi
    printf '    Apple notarization accepted (%s)\n' "$notary_id"
}

write_cask() {
    mkdir -p "$TAP_DIR/Casks"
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
    brew style "$CASK" || die "the cask fails brew style: $CASK"
    brew audit --cask --strict "$TAP_NAME/swift-flac" || die "the cask fails brew audit: $CASK"
}

download_release() {
    local release_id asset_ids asset_name asset_id
    release_id="$(gh release view "$RELEASE_TAG" --repo "$TAP_REPO" --json databaseId --jq .databaseId)"
    asset_ids="$(gh api "repos/$TAP_REPO/releases/$release_id/assets" --paginate --jq '.[] | [.name, .id] | @tsv')"
    mkdir -p "$WORK/public"
    for asset_name in "$ARCHIVE_NAME" "$CHECKSUM_NAME"; do
        asset_id="$(awk -F '\t' -v name="$asset_name" '$1 == name { print $2; exit }' <<<"$asset_ids")"
        [[ -n "$asset_id" ]] || die "the release $RELEASE_TAG is missing $asset_name"
        gh api -H 'Accept: application/octet-stream' "repos/$TAP_REPO/releases/assets/$asset_id" \
            > "$WORK/public/$asset_name"
    done
    (cd "$WORK/public" && shasum -a 256 -c "$CHECKSUM_NAME") || die "the released archive does not match its checksum"
    verify_archive "$WORK/public/$ARCHIVE_NAME" "$WORK/verify-public"
}

wait_for_attestation() {
    local since="$1" run_id="" run_state deadline=$((SECONDS + 600))
    while (( SECONDS < deadline )); do
        run_id="$(gh run list --repo "$TAP_REPO" --workflow release-attestation.yml --event release \
            --limit 50 --json databaseId,headBranch,createdAt \
            --jq "map(select(.headBranch == \"$RELEASE_TAG\" and .createdAt >= \"$since\")) | first | .databaseId // empty" \
            2>/dev/null || true)"
        if [[ -n "$run_id" ]]; then
            run_state="$(gh run view "$run_id" --repo "$TAP_REPO" --json status,conclusion \
                --jq '.status + " " + .conclusion' 2>/dev/null || true)"
            case "$run_state" in
                "completed success") return 0 ;;
                completed*) die "the attestation workflow failed: https://github.com/$TAP_REPO/actions/runs/$run_id" ;;
            esac
        fi
        sleep 5
    done
    die "the attestation workflow did not finish within ten minutes (run: ${run_id:-none})"
}

PUBLISHED_AFTER=""
if [[ "$RELEASE_STATE" == published ]]; then
    printf '==> %s is already published; checking it and its cask\n' "$RELEASE_TAG"
    download_release
    SHA256="$(shasum -a 256 "$WORK/public/$ARCHIVE_NAME" | awk '{ print $1 }')"
    write_cask
else
    # --- 1. Build, sign, notarize, staple, package

    printf '==> Building SwiftFLAC %s (%s)\n' "$VERSION" "$BUNDLE_ID"
    APP="$WORK/SwiftFLAC.app"
    VERSION="$VERSION" SKIP_SIGN=1 APP_OUTPUT="$APP" "$ROOT/Tools/build_app.sh"

    printf '==> Signing inside-out with %s\n' "$SIGNING_IDENTITY"
    for path in "${NESTED_CODE[@]}"; do
        codesign --force --options runtime --timestamp --sign "$SIGNING_IDENTITY" "$APP/$path"
    done
    codesign --force --options runtime --timestamp --sign "$SIGNING_IDENTITY" "$APP/Contents/MacOS/SwiftFLAC"
    codesign --force --deep --options runtime --timestamp --sign "$SIGNING_IDENTITY" "$APP"
    codesign --verify --deep --strict "$APP"

    printf '==> Notarizing with profile %s\n' "$NOTARY_PROFILE"
    ditto -c -k --keepParent "$APP" "$WORK/notary.zip"
    notarize_app "$WORK/notary.zip"
    xcrun stapler staple "$APP"
    xcrun stapler validate -q "$APP"

    # Update local .build/SwiftFLAC.app with the signed & stapled release bundle too.
    rm -rf "$ROOT/.build/SwiftFLAC.app"
    ditto "$APP" "$ROOT/.build/SwiftFLAC.app"

    mkdir -p "$WORK/package"
    ditto "$APP" "$WORK/package/SwiftFLAC.app"
    COPYFILE_DISABLE=1 tar --uid 0 --gid 0 --uname root --gname wheel \
        -czf "$WORK/$ARCHIVE_NAME" -C "$WORK/package" SwiftFLAC.app
    SHA256="$(shasum -a 256 "$WORK/$ARCHIVE_NAME" | awk '{ print $1 }')"
    printf '%s  %s\n' "$SHA256" "$ARCHIVE_NAME" > "$WORK/$CHECKSUM_NAME"

    printf '==> Verifying local archive (codesign, stapler, Gatekeeper spctl, arch, icon)\n'
    verify_archive "$WORK/$ARCHIVE_NAME" "$WORK/verify-local"

    # --- 2. Cask audit, then draft release in tap

    write_cask
    printf '==> Uploading draft release %s to %s\n' "$RELEASE_TAG" "$TAP_REPO"
    git -C "$TAP_DIR" push --quiet origin "HEAD:refs/tags/$RELEASE_TAG"
    RELEASE_NOTES="SwiftFLAC $VERSION for macOS 15 or later, on Apple Silicon. Signed with Developer ID and notarized by Apple.

\`\`\`sh
brew trust --tap $TAP_NAME
brew tap $TAP_NAME
brew install --cask swift-flac
\`\`\`

Or download \`$ARCHIVE_NAME\` and move SwiftFLAC.app to Applications.

Changes: https://github.com/$SOURCE_REPO/blob/$SOURCE_TAG/CHANGELOG.md
Source code: https://github.com/$SOURCE_REPO/tree/$SOURCE_TAG
License: AGPL-3.0-only (optional commercial license available), with additional terms for the SwiftFLAC name and icon (NOTICE). No warranty."
    gh release create "$RELEASE_TAG" \
        --repo "$TAP_REPO" \
        --draft \
        --verify-tag \
        --title "SwiftFLAC $VERSION" \
        --notes "$RELEASE_NOTES"
    gh release upload "$RELEASE_TAG" "$WORK/$ARCHIVE_NAME" "$WORK/$CHECKSUM_NAME" --repo "$TAP_REPO"

    download_release
    cmp -s "$WORK/$ARCHIVE_NAME" "$WORK/public/$ARCHIVE_NAME" || die "the uploaded archive differs from the built one"

    # --- 3. Push source main & tag (+ source repo GitHub Release)

    printf '==> Pushing main and %s to %s\n' "$SOURCE_TAG" "$SOURCE_REPO"
    git push --quiet origin main
    [[ -n "$LOCAL_TAG_COMMIT" ]] || git tag -a "$SOURCE_TAG" -m "SwiftFLAC $VERSION"
    [[ -n "$REMOTE_TAG_COMMIT" ]] || git push --quiet origin "refs/tags/$SOURCE_TAG"

    if gh release view "$SOURCE_TAG" --repo "$SOURCE_REPO" >/dev/null 2>&1; then
        gh release upload "$SOURCE_TAG" "$WORK/$ARCHIVE_NAME" "$WORK/$CHECKSUM_NAME" --repo "$SOURCE_REPO" --clobber
    else
        gh release create "$SOURCE_TAG" "$WORK/$ARCHIVE_NAME" "$WORK/$CHECKSUM_NAME" \
            --repo "$SOURCE_REPO" \
            --title "SwiftFLAC $VERSION" \
            --notes "$RELEASE_NOTES"
    fi

    # --- 4. Publish tap release

    PUBLISHED_AFTER="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    gh release edit "$RELEASE_TAG" --repo "$TAP_REPO" --draft=false >/dev/null
    [[ "$(gh release view "$RELEASE_TAG" --repo "$TAP_REPO" --json isDraft --jq .isDraft)" == false ]] || \
        die "GitHub did not publish $RELEASE_TAG"
fi

# --- 4, continued: wait for & verify GitHub build-provenance attestation

printf '==> Waiting for release attestation\n'
wait_for_attestation "$PUBLISHED_AFTER"
ATTESTED=0
for attempt in 1 2 3; do
    if GH_PAGER=cat gh attestation verify "$WORK/public/$ARCHIVE_NAME" \
        --repo "$TAP_REPO" \
        --signer-workflow "$TAP_REPO/.github/workflows/release-attestation.yml" \
        >/dev/null; then
        ATTESTED=1
        break
    fi
    sleep $((attempt * 2))
done
[[ "$ATTESTED" == 1 ]] || die "the archive's attestation does not verify; the release is published but the cask is not"

# --- 5. Commit & push Homebrew cask

if [[ -n "$(git -C "$TAP_DIR" status --porcelain -- Casks/swift-flac.rb)" ]]; then
    git -C "$TAP_DIR" add Casks/swift-flac.rb
    git -C "$TAP_DIR" commit --quiet -m "Publish SwiftFLAC v$VERSION"
fi
git -C "$TAP_DIR" fetch --quiet origin main
if git -C "$TAP_DIR" merge-base --is-ancestor HEAD origin/main; then
    printf '==> The tap already has this cask\n'
    CASK_PUBLISHED=1
else
    printf '==> Publishing the cask\n'
    for attempt in 1 2 3; do
        if git -C "$TAP_DIR" push --quiet origin HEAD:main; then
            CASK_PUBLISHED=1
            break
        fi
        (( attempt < 3 )) || break
        git -C "$TAP_DIR" pull --quiet --rebase origin main || {
            git -C "$TAP_DIR" rebase --abort || true
            break
        }
    done
    [[ "$CASK_PUBLISHED" == 1 ]] || \
        die "could not push the cask; it is committed in $TAP_DIR, so push it from there"
fi

printf '\nSwiftFLAC %s is released (signed, notarized, stapled, and attested).\n' "$VERSION"
printf 'Release: https://github.com/%s/releases/tag/%s\n' "$TAP_REPO" "$RELEASE_TAG"
printf 'SHA-256: %s\n' "$SHA256"
printf 'Install: brew install --cask swift-flac\n'
