#!/usr/bin/env bash
#
# Build the DMG users download: the app, an Applications shortcut, and the
# picture drawn by background.mjs. Needs `brew install create-dmg`.
#
# Usage: scripts/dmg/build.sh <path/to/Nazar.app> <output.dmg>
#
set -euo pipefail

APP_PATH="$1"
DMG_PATH="$2"
DMG_DIR="$(cd "$(dirname "$0")" && pwd)"

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

# One TIFF holds both sizes, so Finder picks the sharp one on Retina displays.
tiffutil -cathidpicheck "$DMG_DIR/background.png" "$DMG_DIR/background@2x.png" \
    -out "$WORK_DIR/background.tiff"

# background.mjs draws around these icon positions. Change both together.
create-dmg \
    --volname "Nazar" \
    --volicon "$APP_PATH/Contents/Resources/AppIcon.icns" \
    --background "$WORK_DIR/background.tiff" \
    --window-pos 200 120 \
    --window-size 640 444 \
    --icon-size 128 \
    --text-size 13 \
    --icon "$(basename "$APP_PATH")" 160 220 \
    --app-drop-link 480 220 \
    --no-internet-enable \
    "$DMG_PATH" \
    "$APP_PATH"
