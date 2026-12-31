#!/usr/bin/env bash
# Temporary. Run after update-rehearsal.sh: checks the relaunched app, then updates
# an old copy that watches services and checks that they are still there.
set -euo pipefail
OLD=$1 NEW=$2 BUILD=$3
[[ -n "${GITHUB_ACTIONS:-}" ]] || exit 1
OUT="$PWD/.verify/evidence/update"; APP=/Applications/Nazar.app
PREFS="$HOME/Library/Containers/com.moollapps.StatusMonitor/Data/Library/Preferences/com.moollapps.StatusMonitor"
ax() { local cmd=$1; shift; "$RUNNER_TEMP/ax" "$cmd" "$PID" "$@"; }
info() { /usr/libexec/PlistBuddy -c "Print :$1" "$APP/Contents/Info.plist"; }
shot() {
  screencapture -x "$OUT/$1.screen.png"
  local id; id=$(ax windows | awk '$2 == "layer=0" || $2 == "layer=3" || $2 == "layer=25" { print $1; exit }')
  [[ -z "$id" ]] || screencapture -x -o -l "$id" "$OUT/$1.win0.png"
}
trap 'echo "FAIL at line $LINENO"; ax windows || true; ax dump | head -80 || true; screencapture -x "$OUT/FAIL.screen.png"' ERR
panel() { ax wait "Settings and more" --timeout 2 > /dev/null 2>&1 || { ax statusitem; ax wait "Settings and more" --timeout 5; }; }
is_new() {
  echo "installed $(info CFBundleShortVersionString) build $(info CFBundleVersion)"
  if [[ "$(info CFBundleShortVersionString)" != "$NEW" || "$(info CFBundleVersion)" != "$BUILD" ]]; then return 1; fi
  codesign --verify --deep --strict "$APP"
  spctl --assess --type execute -vv "$APP"
}

PID=$(pgrep -x Nazar)
is_new
panel
shot new-fresh
echo "PASS opens-after-update"

kill "$PID"; while pgrep -x Nazar > /dev/null; do sleep 0.5; done
hdiutil attach -quiet -nobrowse -mountpoint "$RUNNER_TEMP/old" "$RUNNER_TEMP/old.dmg"
rm -rf "$APP"; ditto "$RUNNER_TEMP/old/Nazar.app" "$APP"
hdiutil detach -quiet "$RUNNER_TEMP/old"
defaults write "$PREFS" SULastCheckTime -date "$(date -u '+%Y-%m-%d %H:%M:%S +0000')"
open "$APP"
for _ in $(seq 40); do PID=$(pgrep -x Nazar) && break; sleep 0.5; done
echo "running $(info CFBundleShortVersionString)"
ax wait "Welcome to Nazar"
ax press onboarding-browse
ax wait "Service Catalog"
ax focus catalog-search; ax type "GitHub"; ax press catalog-toggle-github; ax wait "1 monitoring"
ax focus catalog-search; ax key cmd-a; ax type "Stripe"; ax press catalog-toggle-stripe; ax wait "2 monitoring"
ax key cmd-w
panel
ax wait service-row-github --timeout 30; ax wait service-row-stripe --timeout 30
shot old-services
ax key escape
ax statusitem --right
ax press "Check for Updates…"
ax wait "Install Update" --timeout 30
old_pid=$PID
ax press "Install Update"
ax wait "Install and Relaunch" --timeout 120
ax press "Install and Relaunch" || true
for _ in $(seq 60); do
  PID=$(pgrep -x Nazar || true)
  if [[ -n "$PID" && "$PID" != "$old_pid" ]]; then break; fi
  sleep 1
done
if [[ -z "$PID" || "$PID" == "$old_pid" ]]; then echo "FAIL: did not relaunch"; exit 1; fi
is_new
panel
ax wait service-row-github --timeout 30; ax wait service-row-stripe --timeout 30
sleep 5
shot new-services
echo "PASS keeps-services"
ax click service-row-github; ax wait detail-back
shot new-detail
ax press detail-back; ax wait service-row-github
ax key escape
ax statusitem --right; ax press "About Nazar"; ax wait "Version $NEW" --contains
shot new-about
sleep 5
if [[ "$(pgrep -x Nazar)" != "$PID" ]]; then echo "FAIL: app quit"; exit 1; fi
if ls "$HOME"/Library/Logs/DiagnosticReports/Nazar* 2> /dev/null; then echo "FAIL: crash report"; exit 1; fi
echo "PASS opens-properly"
