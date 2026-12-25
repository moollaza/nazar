#!/usr/bin/env bash
#
# Build, sign, notarize, and DMG a Release build of Nazar, then upload it to
# the draft GitHub release release-please made and publish that release.
#
# One-time setup (only you know the password, so this step is manual):
#   xcrun notarytool store-credentials AC_PASSWORD \
#       --apple-id you@example.com \
#       --team-id  W4HBM3A7DC \
#       --password <app-specific-password-from-appleid.apple.com>
#
# That stores the credentials securely in the macOS Keychain. This script
# references the profile by name — no secrets in repo, env, or shell history.
# Set KEYCHAIN_PROFILE to use a differently named notarytool profile.
#
# Usage:
#   scripts/release.sh                         # build, notarize, DMG, upload, publish
#   KEYCHAIN_PROFILE=Notary scripts/release.sh # use a custom Keychain profile
#   scripts/release.sh --dry-run               # sign, notarize, staple, appcast: no upload
#   scripts/release.sh --skip-notarize         # local test build: no Apple round-trip, no upload
#
# Sparkle appcast signing needs the EdDSA private key in the Keychain under
# `sparkle-ed-private-key`, reachable through the `secret` wrapper. The key is
# only ever piped into generate_appcast — never assigned or printed, and this
# script never writes it to disk. See README "Releasing" for the one-time setup.
#
# Without a login Keychain (.github/workflows/release.yml), pass the keys as
# files instead:
#   SPARKLE_KEY_FILE  Sparkle EdDSA private key; replaces `secret`
#   NOTARY_KEY_FILE   App Store Connect API key (.p8); replaces the profile,
#                     and needs NOTARY_KEY_ID and NOTARY_ISSUER_ID
#
# Output: build/release/Nazar.dmg   (notarized + stapled)
#         build/release/appcast.xml (signed)
#

set -euo pipefail

SCHEME="StatusMonitor"
PROJECT="StatusMonitor.xcodeproj"
SIGNING_IDENTITY="Developer ID Application"
KEYCHAIN_PROFILE="${KEYCHAIN_PROFILE:-AC_PASSWORD}"
OUTPUT_DIR="build/release"
ARCHIVE_PATH="$OUTPUT_DIR/StatusMonitor.xcarchive"
EXPORT_DIR="$OUTPUT_DIR/export"
EXPORT_OPTIONS="scripts/ExportOptions.plist"
PUBLIC_APP_NAME="Nazar.app"
LEGACY_APP_NAME="StatusMonitor.app"
VERSION_XCCONFIG="Config/Version.xcconfig"
SPARKLE_KEY_NAME="sparkle-ed-private-key"
PACKAGES_DIR="$OUTPUT_DIR/SourcePackages"
SPARKLE_BIN="$PACKAGES_DIR/artifacts/sparkle/Sparkle/bin"
APPCAST_PATH="$OUTPUT_DIR/appcast.xml"
APPCAST_STAGING="$OUTPUT_DIR/appcast-staging"
REPO="moollaza/nazar"

# Print a setting's value from the version xcconfig, minus trailing comments.
xcconfig_value() {
    sed -nE "s|^[[:space:]]*$1[[:space:]]*=[[:space:]]*([^/[:space:]]+).*|\1|p" "$VERSION_XCCONFIG" | head -1
}

# The Sparkle private key, on stdout. Only ever piped into generate_appcast.
sparkle_key() {
    if [[ -n "${SPARKLE_KEY_FILE:-}" ]]; then
        cat "$SPARKLE_KEY_FILE"
    else
        secret get "$SPARKLE_KEY_NAME"
    fi
}

NOTARIZE=1
PUBLISH=1
for arg in "$@"; do
    case "$arg" in
        --dry-run) PUBLISH=0; TEST_FLAG="$arg" ;;
        --skip-notarize) NOTARIZE=0; PUBLISH=0; TEST_FLAG="$arg" ;;
        *)
            echo "✗ Unknown argument: $arg (expected --dry-run or --skip-notarize)"
            exit 1
            ;;
    esac
done

# Ensure we're at the repo root.
cd "$(dirname "$0")/.."

# Config/Version.xcconfig is the single source for the app version;
# release-please bumps its MARKETING_VERSION in the same Release PR that
# produces the tag. The tag and the xcconfig must agree, or the GitHub
# release and CFBundleShortVersionString would diverge.
TAG_VERSION=$(git describe --tags --abbrev=0 2>/dev/null | sed 's/^v//' || true)
XCCONFIG_VERSION=$(xcconfig_value MARKETING_VERSION)
XCCONFIG_BUILD=$(xcconfig_value CURRENT_PROJECT_VERSION)

if [[ -z "$XCCONFIG_VERSION" || ! "$XCCONFIG_BUILD" =~ ^[0-9]+$ ]]; then
    echo "✗ Could not read MARKETING_VERSION / CURRENT_PROJECT_VERSION from $VERSION_XCCONFIG"
    exit 1
fi
if [[ -n "$TAG_VERSION" && "$TAG_VERSION" != "$XCCONFIG_VERSION" ]]; then
    echo "✗ Version drift: git tag=v$TAG_VERSION, $VERSION_XCCONFIG=$XCCONFIG_VERSION"
    echo "  Run this from the release tag commit (\`git checkout v$TAG_VERSION\`)."
    exit 1
fi
# A matching xcconfig isn't enough: main between releases still reads the old
# version, so building there ships unreleased commits under the last tag.
if [[ -n "$TAG_VERSION" && "$(git rev-parse HEAD)" != "$(git rev-list -n1 "v$TAG_VERSION")" ]]; then
    if [[ "$PUBLISH" -eq 0 ]]; then
        echo "⚠ HEAD is not the v$TAG_VERSION commit — test build only ($TEST_FLAG)"
    else
        echo "✗ HEAD is not the v$TAG_VERSION commit."
        echo "  Run this from the tag commit: \`git checkout v$TAG_VERSION\`."
        exit 1
    fi
fi
VERSION="$XCCONFIG_VERSION"

# CFBundleVersion must strictly increase across releases (Sparkle compares
# it; App Store Connect rejects non-increasing uploads). Derive it from the
# commit count so it can't be forgotten, floored at the xcconfig value.
if [[ "$(git rev-parse --is-shallow-repository)" == "true" ]]; then
    echo "✗ Shallow clone: commit count is wrong. Run \`git fetch --unshallow\`."
    exit 1
fi
BUILD=$(git rev-list --count HEAD)
if (( BUILD < XCCONFIG_BUILD )); then
    BUILD="$XCCONFIG_BUILD"
fi

# The same name in every release, so usenazar.com/download (website/_redirects)
# can point at releases/latest/download/Nazar.dmg.
DMG_NAME="Nazar.dmg"
DMG_PATH="$OUTPUT_DIR/$DMG_NAME"

echo "═══════════════════════════════════════════════════════════"
echo "  Nazar release: v$VERSION (build $BUILD)"
echo "═══════════════════════════════════════════════════════════"

# ── 0. Preflight ─────────────────────────────────────────────
# Everything the tail of this script needs, checked before the ~20 minutes of
# archiving and notarization. A missing Keychain entry should cost seconds.
echo
echo "▶ 0/8  Preflight…"

if [[ -n "${SPARKLE_KEY_FILE:-}" ]]; then
    if [[ ! -s "$SPARKLE_KEY_FILE" ]]; then
        echo "✗ SPARKLE_KEY_FILE is missing or empty — the appcast can't be signed."
        exit 1
    fi
else
    if ! command -v secret >/dev/null 2>&1; then
        echo "✗ \`secret\` wrapper not found — it reads the Sparkle signing key from the Keychain."
        exit 1
    fi
    if ! secret has "$SPARKLE_KEY_NAME" >/dev/null 2>&1; then
        echo "✗ Keychain has no \`$SPARKLE_KEY_NAME\` — the appcast can't be signed."
        echo "  See README \"Releasing\" for the one-time key setup."
        exit 1
    fi
fi
echo "  ✓ Sparkle signing key present"

if [[ -n "${NOTARY_KEY_FILE:-}" ]]; then
    NOTARY_AUTH=(--key "$NOTARY_KEY_FILE" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER_ID")
else
    NOTARY_AUTH=(--keychain-profile "$KEYCHAIN_PROFILE")
fi

if ! command -v create-dmg >/dev/null 2>&1; then
    echo "✗ \`create-dmg\` not found — it lays out the DMG window. Run \`brew install create-dmg\`."
    exit 1
fi
echo "  ✓ create-dmg present"

# The appcast's release notes come from the GitHub release body, and both
# files upload to that release. release-please creates it as a draft; a
# published one already serves users, and uploading over it would swap live
# files under them.
HAVE_RELEASE=0
if IS_DRAFT=$(gh release view "v$VERSION" --repo "$REPO" --json isDraft --jq .isDraft 2>/dev/null); then
    HAVE_RELEASE=1
    if [[ "$IS_DRAFT" != "true" && "$PUBLISH" -eq 1 ]]; then
        echo "✗ GitHub release v$VERSION is already published. This script only publishes drafts."
        exit 1
    fi
    echo "  ✓ GitHub release v$VERSION exists (draft: $IS_DRAFT)"
elif [[ "$PUBLISH" -eq 0 ]]; then
    echo "  ⚠ No GitHub release v$VERSION — using placeholder release notes ($TEST_FLAG)"
else
    echo "✗ No GitHub release v$VERSION — merge the release-please PR first."
    exit 1
fi

rm -rf "$OUTPUT_DIR"
mkdir -p "$OUTPUT_DIR"

# ── 1. Archive ───────────────────────────────────────────────
echo
echo "▶ 1/8  Archiving Release build…"
xcodebuild archive \
    -project "$PROJECT" \
    -scheme "$SCHEME" \
    -configuration Release \
    -archivePath "$ARCHIVE_PATH" \
    -destination "generic/platform=macOS" \
    -clonedSourcePackagesDirPath "$PACKAGES_DIR" \
    CODE_SIGN_IDENTITY="$SIGNING_IDENTITY" \
    CODE_SIGN_STYLE=Manual \
    CURRENT_PROJECT_VERSION="$BUILD" \
    | xcbeautify --quiet 2>/dev/null \
    || xcodebuild archive \
        -project "$PROJECT" \
        -scheme "$SCHEME" \
        -configuration Release \
        -archivePath "$ARCHIVE_PATH" \
        -destination "generic/platform=macOS" \
        -clonedSourcePackagesDirPath "$PACKAGES_DIR" \
        CODE_SIGN_IDENTITY="$SIGNING_IDENTITY" \
        CODE_SIGN_STYLE=Manual \
        CURRENT_PROJECT_VERSION="$BUILD"

# ── 2. Export signed .app ────────────────────────────────────
echo
echo "▶ 2/8  Exporting signed .app…"
xcodebuild -exportArchive \
    -archivePath "$ARCHIVE_PATH" \
    -exportPath "$EXPORT_DIR" \
    -exportOptionsPlist "$EXPORT_OPTIONS"

APP_PATH="$EXPORT_DIR/$PUBLIC_APP_NAME"
LEGACY_APP_PATH="$EXPORT_DIR/$LEGACY_APP_NAME"
if [[ ! -d "$APP_PATH" && -d "$LEGACY_APP_PATH" ]]; then
    rm -rf "$APP_PATH"
    mv "$LEGACY_APP_PATH" "$APP_PATH"
fi
if [[ ! -d "$APP_PATH" ]]; then
    echo "✗ Expected app at $APP_PATH — export failed?"
    exit 1
fi

# Backstop: the shipped bundle must report the version we're naming it.
PLIST="$APP_PATH/Contents/Info.plist"
APP_VERSION=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" "$PLIST")
APP_BUILD=$(/usr/libexec/PlistBuddy -c "Print CFBundleVersion" "$PLIST")
if [[ "$APP_VERSION" != "$VERSION" || "$APP_BUILD" != "$BUILD" ]]; then
    echo "✗ Bundle reports $APP_VERSION ($APP_BUILD), expected $VERSION ($BUILD)"
    exit 1
fi

# Verify signature before we package it.
echo "  Verifying signature…"
codesign -vvv --deep --strict "$APP_PATH"
spctl --assess --type execute --verbose "$APP_PATH" || \
    echo "  ⚠ spctl assessment warning (expected until notarized)"

# ── 3. Notarize + staple the .app ────────────────────────────
# Staple the .app BEFORE packaging it in the DMG. Stapling only the DMG
# isn't enough: when the user drags Nazar.app to /Applications,
# the ticket goes with the DMG they discard, not with the .app that
# lives on. An unstapled .app works (Gatekeeper phones home), but fails
# on a user who is offline on first launch — common for remote workers.
if [[ "$NOTARIZE" -eq 0 ]]; then
    echo
    echo "▶ 3/8  Skipping .app notarization (--skip-notarize)"
else
    echo
    echo "▶ 3/8  Notarizing the .app (first of two notary submissions)…"
    APP_ZIP="$OUTPUT_DIR/Nazar.app.zip"
    ditto -c -k --keepParent "$APP_PATH" "$APP_ZIP"
    xcrun notarytool submit "$APP_ZIP" \
        "${NOTARY_AUTH[@]}" \
        --wait
    rm -f "$APP_ZIP"

    echo "  Stapling ticket to .app…"
    xcrun stapler staple "$APP_PATH"
    xcrun stapler validate "$APP_PATH"
fi

# ── 4. Build DMG (containing the now-stapled .app) ───────────
echo
echo "▶ 4/8  Building DMG ($DMG_NAME)…"

scripts/dmg/build.sh "$APP_PATH" "$DMG_PATH"

# Sign the disk image before notarization so Gatekeeper can assess the DMG
# itself, not just the app inside it.
echo "  Signing DMG…"
codesign --force --sign "$SIGNING_IDENTITY" --timestamp "$DMG_PATH"

# ── 5. Notarize + staple the DMG ─────────────────────────────
# Separately notarize the DMG itself so Gatekeeper is happy when the
# user double-clicks the downloaded .dmg (before they've even copied
# the .app anywhere).
if [[ "$NOTARIZE" -eq 0 ]]; then
    echo
    echo "▶ 5/8  Skipping DMG notarization (--skip-notarize)"
    echo "▶ 6/8  Skipping DMG stapling (--skip-notarize)"
else
    echo
    echo "▶ 5/8  Notarizing the DMG (second notary submission)…"
    xcrun notarytool submit "$DMG_PATH" \
        "${NOTARY_AUTH[@]}" \
        --wait

    echo
    echo "▶ 6/8  Stapling ticket to DMG…"
    xcrun stapler staple "$DMG_PATH"
    xcrun stapler validate "$DMG_PATH"
fi

# ── 7. Sign the appcast ──────────────────────────────────────
# Must run AFTER stapling: stapling rewrites the DMG, so a signature made
# before it would not match the bytes users download.
echo
echo "▶ 7/8  Generating signed appcast…"

if [[ ! -x "$SPARKLE_BIN/generate_appcast" ]]; then
    echo "✗ generate_appcast not found at $SPARKLE_BIN"
    echo "  The archive step should have resolved Sparkle into $PACKAGES_DIR."
    exit 1
fi

# Stage this release alone so the appcast holds exactly one item — Sparkle
# only needs the newest. The notes file's name must match the DMG's stem for
# generate_appcast to pair them up.
NOTES_PATH="$APPCAST_STAGING/${DMG_NAME%.dmg}.md"
rm -rf "$APPCAST_STAGING"
mkdir -p "$APPCAST_STAGING"
cp "$DMG_PATH" "$APPCAST_STAGING/"
if [[ "$HAVE_RELEASE" -eq 1 ]]; then
    gh release view "v$VERSION" --repo "$REPO" --json body --jq .body \
        > "$NOTES_PATH"
else
    echo "Dry run — no release notes." > "$NOTES_PATH"
fi

sparkle_key | "$SPARKLE_BIN/generate_appcast" \
    --ed-key-file - \
    --download-url-prefix "https://github.com/$REPO/releases/download/v$VERSION/" \
    --link "https://usenazar.com" \
    --embed-release-notes \
    "$APPCAST_STAGING"

mv "$APPCAST_STAGING/appcast.xml" "$APPCAST_PATH"
rm -rf "$APPCAST_STAGING"

# Post-check: a wrong version or a missing signature only shows up as a
# silent no-update for every user, so fail here instead. generate_appcast
# writes the versions as child elements and only the signature as an
# enclosure attribute.
ITEM_COUNT=$(grep -c "<item>" "$APPCAST_PATH" || true)
if [[ "$ITEM_COUNT" != "1" ]]; then
    echo "✗ Appcast has $ITEM_COUNT items, expected exactly 1"
    exit 1
fi
for expected in \
    "<sparkle:version>$BUILD</sparkle:version>" \
    "<sparkle:shortVersionString>$VERSION</sparkle:shortVersionString>" \
    "sparkle:edSignature=\"" \
    "v$VERSION/$DMG_NAME"
do
    if ! grep -q "$expected" "$APPCAST_PATH"; then
        echo "✗ Appcast is missing: $expected"
        exit 1
    fi
done
echo "  ✓ appcast.xml: 1 item, v$VERSION (build $BUILD), signed"

if [[ "$PUBLISH" -eq 0 ]]; then
    echo
    echo "═══════════════════════════════════════════════════════════"
    echo "  ✓ Test build: $DMG_PATH"
    echo "  ✓ Appcast:    $APPCAST_PATH"
    echo
    if [[ "$NOTARIZE" -eq 0 ]]; then
        echo "  ⚠ --skip-notarize: this DMG is not notarized and this appcast"
        echo "    describes it. Nothing was uploaded. Do NOT upload either."
    else
        echo "  ⚠ --dry-run: the DMG is notarized and the appcast is signed."
        echo "    Nothing was uploaded or published."
    fi
    echo "═══════════════════════════════════════════════════════════"
    exit 0
fi

# ── 8. Upload, publish, and check what users get ─────────────
# The release stays a draft until both files are on it, so the Download
# button and the update feed never point at a release without them.
echo
echo "▶ 8/8  Uploading to v$VERSION and publishing…"
# --latest would move the Download button and the feed back to an older version.
LIVE=$(gh release view --repo "$REPO" --json tagName --jq .tagName)
if [[ "$(printf '%s\n' "$LIVE" "v$VERSION" | sort -V | tail -n1)" != "v$VERSION" ]]; then
    echo "✗ $LIVE is already published and newer than v$VERSION. Nothing was uploaded."
    exit 1
fi
# --clobber lets a re-run replace files from an earlier, interrupted run.
gh release upload "v$VERSION" "$DMG_PATH" "$APPCAST_PATH" --repo "$REPO" --clobber
# --target main: GitHub refuses to let GITHUB_TOKEN publish a release whose
# target commit differs from the default branch in .github/workflows/. The tag
# already exists, so the target is only used for that check.
gh release edit "v$VERSION" --repo "$REPO" --draft=false --latest --target main

# Fetch both files from where usenazar.com redirects users and installed
# copies, and compare bytes. Not through usenazar.com, because Cloudflare's bot
# protection answers 403 to GitHub's runners; check-download-redirect.py covers
# the redirects. GitHub can take a few seconds to move releases/latest.
LATEST="https://github.com/$REPO/releases/latest/download"
serves() { curl -fsSL "$1" | cmp -s - "$2"; }
for attempt in 1 2 3 4 5 6; do
    serves "$LATEST/appcast.xml" "$APPCAST_PATH" \
        && serves "$LATEST/$DMG_NAME" "$DMG_PATH" \
        && break
    if (( attempt == 6 )); then
        echo "✗ v$VERSION is published, but $LATEST"
        echo "  does not serve the files built here. Check the release assets."
        echo "  Don't re-run this script. To replace them, see README \"Releasing\"."
        exit 1
    fi
    sleep 10
done
echo "  ✓ The latest-release links serve v$VERSION"

echo
echo "═══════════════════════════════════════════════════════════"
echo "  ✓ v$VERSION published: https://github.com/$REPO/releases/tag/v$VERSION"
echo "═══════════════════════════════════════════════════════════"
