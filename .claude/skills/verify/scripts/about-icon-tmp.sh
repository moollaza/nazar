#!/usr/bin/env bash
# Temporary: is the About window's icon still a placeholder some seconds later?
set -euo pipefail
CASE=$1
[[ -n "${GITHUB_ACTIONS:-}" ]] || exit 1
OUT="$PWD/.verify/evidence/about"; mkdir -p "$OUT"; APP=/Applications/Nazar.app
PREFS="$HOME/Library/Containers/com.moollapps.StatusMonitor/Data/Library/Preferences/com.moollapps.StatusMonitor"
swiftc -O .claude/skills/verify/scripts/ax.swift -o "$RUNNER_TEMP/ax"
ax() { local cmd=$1; shift; "$RUNNER_TEMP/ax" "$cmd" "$PID" "$@"; }
version() { /usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP/Contents/Info.plist"; }
trap 'echo "FAIL at line $LINENO"; ax dump | head -60 || true; screencapture -x "$OUT/FAIL.png"' ERR
launch() {
  open "$APP"
  for _ in $(seq 40); do PID=$(pgrep -x Nazar) && break; sleep 0.5; done
  ax wait "Welcome to Nazar"; ax key escape
  defaults write "$PREFS" SULastCheckTime -date "$(date -u '+%Y-%m-%d %H:%M:%S +0000')"
}
stop() { kill "$PID"; while pgrep -x Nazar > /dev/null; do sleep 0.5; done; }
install() {
  curl -fsSL -o "$RUNNER_TEMP/$1.dmg" "https://github.com/moollaza/nazar/releases/download/v$1/Nazar.dmg"
  hdiutil attach -quiet -nobrowse -mountpoint "$RUNNER_TEMP/m" "$RUNNER_TEMP/$1.dmg"
  rm -rf "$APP"; ditto "$RUNNER_TEMP/m/Nazar.app" "$APP"; hdiutil detach -quiet "$RUNNER_TEMP/m"
}
# about <name>: open it, then a picture at once, after 3 s and after 15 s.
about() {
  ax statusitem --right; ax press "About Nazar"; ax wait "Version " --contains
  local id; id=$(ax windows | awk '$2 == "layer=0" { print $1; exit }')
  for t in 0 3 15; do sleep $((t == 15 ? 12 : t)); screencapture -x -o -l "$id" "$OUT/$1-${t}s.png"; done
  echo "captured $1, Nazar $(version)"
}
case "$CASE" in
fresh) install 1.8.0; launch; about fresh; stop; launch; about fresh-relaunch ;;
update)
  install 1.7.0; launch; stop; launch; about old
  stop; launch
  ax statusitem --right; ax press "Check for Updates…"; ax wait "Install Update" --timeout 30
  old=$PID; ax press "Install Update"; ax wait "Install and Relaunch" --timeout 120
  ax press "Install and Relaunch" || true
  for _ in $(seq 60); do PID=$(pgrep -x Nazar || true); if [[ -n "$PID" && "$PID" != "$old" ]]; then break; fi; sleep 1; done
  sleep 3; ax key escape
  about updated; about updated-again
  stop; launch; about updated-relaunch ;;
esac
