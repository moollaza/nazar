#!/usr/bin/env bash
# "Nazar Test.app": a copy of a branch that a person tries beside their own Nazar.
# It has its own bundle ID, so its services and settings are separate, and it says
# "test" beside the menu bar icon. Debug build: the Simulate items work, updates do not.
# Usage: test-copy.sh build <out>      make <out>/Nazar-Test.zip and its .sha256 (needs Xcode)
#        test-copy.sh check <zip>      open it and add a service (GitHub Actions Macs only)
#        test-copy.sh install <run>    download a Preview run's copy into ~/Applications
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(git -C "$HERE" rev-parse --show-toplevel)"
BID=com.moollapps.StatusMonitor.test
NAME="Nazar Test.app"

# unpack <zip> <folder>: extract, then prove it is a whole, signed test copy.
unpack() {
  ditto -x -k "$1" "$2"
  codesign --verify --deep --strict "$2/$NAME"
  [[ $(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$2/$NAME/Contents/Info.plist") == "$BID" ]] \
    || { echo "$NAME is not the test copy" >&2; exit 1; }
}

case "${1:-}" in
build)
  out=${2:?output folder}; mkdir -p "$out"; out=$(cd "$out" && pwd)
  work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
  cd "$ROOT"
  xcodebuild -project StatusMonitor.xcodeproj -scheme StatusMonitor -configuration Debug \
    -destination 'platform=macOS' -derivedDataPath "$work/dd" \
    PRODUCT_BUNDLE_IDENTIFIER="$BID" \
    INFOPLIST_KEY_CFBundleDisplayName="Nazar Test" INFOPLIST_KEY_CFBundleName="Nazar Test" \
    CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= PROVISIONING_PROFILE_SPECIFIER= \
    ENABLE_HARDENED_RUNTIME=NO \
    build > "$work/build.log" 2>&1 || { grep 'error:' "$work/build.log" >&2 || true; tail -30 "$work/build.log" >&2; exit 1; }
  ditto "$work/dd/Build/Products/Debug/Nazar.app" "$work/$NAME"
  ditto -c -k --keepParent "$work/$NAME" "$out/Nazar-Test.zip"
  cd "$out" && shasum -a 256 Nazar-Test.zip | tee Nazar-Test.zip.sha256
  ;;

check)
  zip=${2:?zip}
  [[ -n "${GITHUB_ACTIONS:-}" ]] || { echo "check runs only on a GitHub Actions Mac" >&2; exit 1; }
  work=$(mktemp -d)
  unpack "$zip" "$work"
  swiftc -O "$HERE/ax.swift" -o "$work/ax"
  open "$work/$NAME"
  for _ in $(seq 40); do pid=$(pgrep -f "$NAME/Contents/MacOS/Nazar") && break; sleep 0.5; done
  ax() { "$work/ax" "$1" "$pid" "${@:2}"; }
  ax wait "Welcome to Nazar" --timeout 15
  if [[ $(ax find OpenAI) == *'"0"'* ]]; then ax press OpenAI; fi
  ax press "Watch " --contains
  ax wait service-row-openai --timeout 30
  [[ -d "$HOME/Library/Containers/$BID" ]]
  sleep 5; screencapture -x "$(dirname "$zip")/test-copy.png"
  kill "$pid"
  ;;

install)
  run=${2:?run id}
  if pgrep -f "$NAME/Contents/MacOS/Nazar" > /dev/null; then echo "quit Nazar Test first" >&2; exit 1; fi
  work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
  cd "$ROOT"
  gh run download "$run" --name nazar-test --dir "$work"
  (cd "$work" && shasum -a 256 -c Nazar-Test.zip.sha256)
  unpack "$work/Nazar-Test.zip" "$work"
  mkdir -p "$HOME/Applications"
  rm -rf "${HOME:?}/Applications/$NAME"
  ditto "$work/$NAME" "$HOME/Applications/$NAME"
  echo "installed ~/Applications/$NAME; open it to try it"
  ;;

*)
  sed -n '2,8p' "$0"; exit 1
  ;;
esac
