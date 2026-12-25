#!/usr/bin/env bash
# Update a released Nazar to the newest release the way a user does.
# Usage: update-rehearsal.sh [old version, default 1.6.0]
#
# Installs the old release's DMG in /Applications, checks by hand, then makes the
# daily check due and lets it find the update by itself, installs, and relaunches.
# It replaces /Applications/Nazar.app and uses the real bundle ID, so it runs only
# on a GitHub Actions Mac. It needs no signing keys. It exits 1 if a step failed.
set -euo pipefail
OLD=${1:-1.6.0}
[[ -n "${GITHUB_ACTIONS:-}" ]] || { echo "update-rehearsal.sh runs only on a GitHub Actions Mac" >&2; exit 1; }
HERE="$(cd "$(dirname "$0")" && pwd)"
OUT="$(git -C "$HERE" rev-parse --show-toplevel)/.verify/evidence/update"
APP=/Applications/Nazar.app
PREFS="$HOME/Library/Containers/com.moollapps.StatusMonitor/Data/Library/Preferences/com.moollapps.StatusMonitor"
mkdir -p "$OUT"
swiftc -O "$HERE/ax.swift" -o "$RUNNER_TEMP/ax"

ax() { local cmd=$1; shift; "$RUNNER_TEMP/ax" "$cmd" "$PID" "$@"; }
installed() { /usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist"; }
start() {
  open "$APP"
  for _ in $(seq 40); do PID=$(pgrep -x Nazar) && break; sleep 0.5; done
  ax wait "Welcome to Nazar"
  ax key escape
}
stop() { kill "$PID"; while pgrep -x Nazar > /dev/null; do sleep 0.5; done; }
last_check() { defaults write "$PREFS" SULastCheckTime -date "$1"; }
shot() {
  screencapture -x "$OUT/$1.screen.png"
  local id
  id=$(ax windows | awk '$2 == "layer=0" { print $1; exit }')
  [[ -z "$id" ]] || screencapture -x -o -l "$id" "$OUT/$1.win0.png"
}

curl -fsSL -o "$RUNNER_TEMP/old.dmg" "https://github.com/moollaza/nazar/releases/download/v$OLD/Nazar.dmg"
hdiutil attach -quiet -nobrowse -mountpoint "$RUNNER_TEMP/old" "$RUNNER_TEMP/old.dmg"
ditto "$RUNNER_TEMP/old/Nazar.app" "$APP"
hdiutil detach -quiet "$RUNNER_TEMP/old"
echo "installed $(installed)"

# The first launch checks by itself at once. Launch again with a fresh check
# date, so that only the menu item can open the update window.
start
stop
last_check "$(date -u '+%Y-%m-%d %H:%M:%S +0000')"
start
ax gone "Install Update"
ax statusitem --right
ax find "Check for Updates…" | tee /dev/stderr | grep -qv disabled
ax press "Check for Updates…"
ax wait "Install Update" --timeout 30
shot upd-manual
ax press "Remind Me Later"
stop
echo "PASS upd-manual"

last_check "$(date -u -v-24H -v+45S '+%Y-%m-%d %H:%M:%S +0000')"
start
# Finder in front, as when the user works in another app: Nazar must not take focus.
open -a Finder
ax wait "Install Update" --timeout 150
lsappinfo info -only name "$(lsappinfo front)" | tee /dev/stderr | grep -q Finder
ax statusitem --right
ax wait "Update Available…"
shot upd-scheduled
echo "PASS upd-scheduled"

old_pid=$PID
ax press "Install Update"
ax wait "Install and Relaunch" --timeout 120
# The app quits while it handles the press, so the press itself can report an error.
ax press "Install and Relaunch" || true
for _ in $(seq 60); do
  PID=$(pgrep -x Nazar || true)
  [[ -n "$PID" && "$PID" != "$old_pid" ]] && break
  sleep 1
done
[[ -n "$PID" && "$PID" != "$old_pid" ]] || { echo "FAIL upd-install: Nazar did not relaunch"; exit 1; }
[[ "$(installed)" != "$OLD" ]] || { echo "FAIL upd-install: still $OLD"; exit 1; }
codesign --verify --deep --strict "$APP"
shot upd-relaunched
echo "PASS upd-install: $OLD to $(installed)"
