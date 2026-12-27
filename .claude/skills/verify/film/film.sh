#!/usr/bin/env bash
# Film a journey in the verify build, for a before/after usage video.
# Usage: film.sh setup                       display, recorder, and app build (once per machine)
#        film.sh shoot <film> <look> <out>   run films/<film>.sh in light or dark
#
# It changes the display, the appearance, and the scroll bars, and moves the real
# mouse: GitHub Actions Macs only. NAZAR_ROOT films another checkout of the app.
# `shoot` writes <out>/<film>-<look>.mp4, .log (scene times, read by compose.py),
# and .txt (what each scene says on screen). It exits 1 if a step failed.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
N="$HERE/../scripts/nazar-app.sh"
BIN="${RUNNER_TEMP:-}/film-bin"
[[ -n "${GITHUB_ACTIONS:-}" ]] || { echo "film.sh runs only on a GitHub Actions Mac" >&2; exit 1; }

setup() {
  set -e
  mkdir -p "$BIN"
  clang -fobjc-arc -framework Cocoa "$HERE/display.m" -o "$BIN/display"
  swiftc -O "$HERE/record.swift" -o "$BIN/record"
  "$BIN/display" > "$BIN/display.log" 2>&1 &
  for _ in $(seq 40); do grep -q 'px=' "$BIN/display.log" && break; sleep 0.25; done
  grep '^1 0 0 1200 760 px=2400' "$BIN/display.log" || { echo "no 2x display:"; cat "$BIN/display.log"; exit 1; }
  defaults write -g AppleShowScrollBars -string WhenScrolling
  # GitHub's Macs have Reduce Motion on, which replaces the slides with a fade.
  defaults write com.apple.universalaccess reduceMotion -bool false
  "$N" build
}

# --- What a film script can call. ---

# ax <cmd> [args]: one step. A failed step is logged and filming goes on.
# After a click, CLICKED is when the mouse button was released.
ax() {
  local out
  if out=$("$N" ax "$@" 2>&1); then echo "  ax $*" >> "$LOG"; [[ "$1" != click ]] || CLICKED=${out##* at }
  else echo "MISS ax $*: $(tail -1 <<< "$out" | cut -c1-200)" | tee -a "$LOG"; fi
}
# ticked <label> <0|1>: whether a checkbox is off or on.
ticked() { [[ $("$N" ax find "$1" 2> /dev/null) == *"\"$2\""* ]]; }
has() { "$N" ax wait "$@" --timeout 1 > /dev/null 2>&1; }

# scene <crop> <caption> [speed]: everything until the next scene or end_scene is one captioned shot.
# Crops are x,y,w,h in points on the 1200x760 display. They fit the panel under the
# menu bar icon, the icon and its tooltip, the right side of Settings, and a sheet on it.
# The default speed is 1.5 times real time; 0.1 shows an animation 10 times slower.
# `AT=$CLICKED scene …` starts the shot at the last click, so that both versions line up.
scene() {
  local crop=$1
  case "$1" in
    panel) crop=740,0,460,570 ;;
    icon) crop=850,0,300,372 ;;
    settings) crop=455,60,490,607 ;;
    sheet) crop=390,100,420,520 ;;
  esac
  end_scene
  CAPTION=$2
  mark SCENE "$crop" "$CAPTION" "${3:-1.5}"
}
# end_scene: leave out what happens until the next scene.
end_scene() {
  [[ -n "$CAPTION" ]] || return 0
  mark END
  { echo "## $CAPTION"; "$N" ax dump | grep -E 'AXStaticText|service-row|Nazar —' | sed 's/ @[0-9].*//' | head -60; } >> "$TAKE.txt"
  CAPTION=""
}
mark() {
  local IFS=$'\t'
  printf '%s\t%s\t%s\n' "$1" "${AT:-$(perl -MTime::HiRes=time -e 'printf "%.2f", time')}" "${*:2}" >> "$LOG"
}

open_panel() { has "Settings and more" || ax statusitem; ax wait "Settings and more"; }

# Watch OpenAI, which the first-run screen always offers, then wait until its real
# status is in and close the panel.
watch_openai() {
  if ticked OpenAI 0; then ax press OpenAI; fi
  ax press "Watch " --contains
  ax wait "OpenAI, " --contains --timeout 30
  sleep 8
  ax key escape
}

# --- One take. ---

shoot() {
  local film=$1 look=$2 out=$3 dark=false recorder
  [[ "$film" =~ ^[a-z0-9-]+$ && -f "$HERE/films/$film.sh" ]] || { echo "no film '$film' in $HERE/films" >&2; exit 1; }
  case "$look" in light) ;; dark) dark=true ;; *) echo "look is light or dark, not '$look'" >&2; exit 1 ;; esac
  mkdir -p "$out"
  TAKE="$out/$film-$look"; LOG="$TAKE.log"; CAPTION=""; CLICKED=""
  : > "$LOG"; : > "$TAKE.txt"
  export AX_SLOW=1
  # A film defines `film`, and `prepare` if something must happen before the camera is on.
  prepare() { :; }
  # shellcheck source=/dev/null
  source "$HERE/films/$film.sh"

  osascript -e "tell application \"System Events\" to tell appearance preferences to set dark mode to $dark"
  sleep 2
  "$N" launch --fresh || exit 1
  trap '"$N" clean' EXIT
  ax wait "Welcome to Nazar"
  prepare
  sleep 1

  "$BIN/record" "$TAKE.mp4" >> "$LOG" 2>&1 & recorder=$!
  for _ in $(seq 40); do grep -qE '^(START|FAIL)' "$LOG" && break; sleep 0.25; done
  grep -q '^START' "$LOG" || { echo "the recorder did not start:"; cat "$LOG"; exit 1; }
  sleep 1
  film
  end_scene
  sleep 1
  kill -INT "$recorder"
  for _ in $(seq 60); do kill -0 "$recorder" 2> /dev/null || break; sleep 0.5; done
  grep -q '^DONE' "$LOG" || { echo "the recorder did not finish"; kill -9 "$recorder" 2> /dev/null; exit 1; }
  ls -lh "$TAKE.mp4"
  if grep -q '^MISS' "$LOG"; then exit 1; fi
}

case "${1:-}" in
  setup) setup ;;
  shoot) shoot "${2:?film}" "${3:?look}" "${4:?output folder}" ;;
  *) sed -n '2,10p' "$0"; exit 1 ;;
esac
