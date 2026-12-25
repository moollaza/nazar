#!/usr/bin/env bash
# Drive the user journeys in features/app-*.md against the verify build and
# print one PASS or FAIL line per feature ID. Exits 1 if any failed.
# Run `nazar-app.sh build` first. It uses the real mouse and keyboard.
set -uo pipefail
N="$(cd "$(dirname "$0")" && pwd)/nazar-app.sh"
ax() { "$N" ax "$@"; }
shot() { "$N" shot "$1"; }
failed=0
# check <feature-id> <function>: the first command that fails fails the journey.
# Bash ignores `set -e` inside an `if` or `||`, so read the status afterwards.
check() {
  echo "--- $1"
  (set -e; "$2")
  if [[ $? == 0 ]]; then echo "PASS $1"; else echo "FAIL $1"; failed=1; shot "FAIL-$1"; fi
}

open_panel() {
  ax wait "Settings and more" --timeout 1 >/dev/null 2>&1 && return
  ax statusitem; ax wait "Settings and more" --timeout 5
}
gear() { open_panel; ax press "Settings and more"; ax press "$1"; }
row() { ax rightclick service-row-github; ax press "$1"; }

onboarding() {
  ax wait "Welcome to Nazar" --timeout 10
  shot dash-onboarding
  ax press onboarding-browse
  ax wait "Service Catalog"
  ax gone "Settings and more"
}
catalog_add() {
  ax focus catalog-search; ax type "GitHub"
  ax press catalog-toggle-github
  ax wait "1 monitoring"
  shot cat-added
  ax key cmd-w
  open_panel
  ax wait service-row-github --timeout 30
  shot cat-dashboard
}
persist() {
  "$N" quit; "$N" launch
  open_panel
  ax wait service-row-github --timeout 30
  shot cat-persist
}
toggle() {
  open_panel
  ax key escape; ax gone "Settings and more"
  ax statusitem; ax wait "Settings and more"
  ax statusitem; ax gone "Settings and more"
}
filter() {
  open_panel
  ax wait service-row-github --timeout 30
  ax type "zzz"; ax gone service-row-github
  ax key escape; ax wait service-row-github
}
detail() {
  open_panel
  ax click service-row-github
  ax wait detail-view-status-page
  shot dash-detail
  ax press detail-back; ax wait service-row-github
}
refresh() {
  gear "Refresh Now"
  sleep 1
  "$N" log "Manual refresh triggered" | grep -q .
}
outage() {
  open_panel
  row "Simulate Major Outage"
  ax wait "GitHub, Major Outage" --contains
  ax wait "Nazar — 1 issue"
  shot alert-outage
  row "Mute Notifications"
  ax wait "Nazar — 1 muted issue"
  ax wait "1 muted issue"
  shot alert-outage-muted
  row "Unmute Notifications"
  ax wait "Nazar — 1 issue"
}
recover() {
  open_panel
  row "Reset to Operational"
  ax wait "GitHub, Recovered" --contains
  ax wait "Nazar — All operational"
  shot alert-recover
}
mute() {
  open_panel
  row "Mute Notifications"; ax wait ", muted" --contains
  row "Unmute Notifications"; ax gone ", muted" --contains
  ax find service-row-github
}
context_menu() {
  ax key escape || true
  ax gone "Settings and more"
  ax statusitem --right
  ax wait "Check for Updates…" | tee /dev/stderr | grep -q disabled
  shot upd-menu
  ax press "Settings…"
  ax wait "Monitored Services"
}
custom() {
  ax press "Add Custom..."; ax wait "Add Custom Service"
  ax focus custom-service-name; ax type "Example"
  ax focus custom-service-url; ax type "http://www.cloudflarestatus.com"
  ax wait "URL must be a valid https:// address with a host"
  ax find "Add" | tee /dev/stderr | grep -q disabled
  shot custom-reject
  ax key cmd-a; ax type "https://www.cloudflarestatus.com"
  ax gone "URL must be a valid https:// address with a host"
  # On by default: Add would open a GitHub issue form in the browser.
  ax press "Suggest this service for the built-in catalog"
  ax press "Add"
  ax gone "Add Custom Service"
  ax key cmd-w
  open_panel
  ax wait service-row-Example --timeout 30
  shot custom-accept
}
catalog_remove() {
  gear "Browse Catalog"
  ax wait "Service Catalog"
  ax focus catalog-search; ax key cmd-a; ax type "GitHub"
  ax press catalog-toggle-github
  ax wait "0 monitoring"
  ax key cmd-w
  open_panel
  ax gone service-row-github
  shot cat-remove
}

"$N" launch --fresh || exit 1
trap '"$N" clean' EXIT
"$N" doctor || exit 1
check dash-onboarding onboarding
check cat-add catalog_add
check cat-persist persist
check dash-toggle toggle
check dash-filter filter
check dash-detail detail
check dash-refresh refresh
check alert-row outage
check alert-recover recover
check alert-mute mute
check upd-menu context_menu
check custom-accept custom
check cat-remove catalog_remove
echo "evidence: $("$N" evidence)"
exit $failed
