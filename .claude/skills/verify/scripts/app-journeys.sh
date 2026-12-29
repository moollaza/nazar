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
  # A journey that failed can leave a service open, also while the panel is closed.
  ax find detail-back >/dev/null 2>&1 || ax statusitem
  if ax wait detail-back --timeout 1 >/dev/null 2>&1; then ax press detail-back; fi
  ax wait "Settings and more" --timeout 5
}
open_settings_tab() { ax click "$1"; ax wait "$2"; }
gear() { open_panel; ax press "Settings and more"; ax press "$1"; }
# A real check replaces a simulated outage, and a new service is checked every minute.
# Needs exactly one service at 1m.
check_rarely() {
  gear "Settings…"; ax wait "Browse Catalog"
  ax press "1m"; ax press "15m"; ax gone "1m"
  ax key cmd-w
}
row() { ax rightclick service-row-github; ax press "$1"; }

# ticked <checkbox>: its value, "0" or "1", with the quotes.
ticked() { ax find "$1" | grep -oE '"[01]"'; }
onboarding() {
  ax wait "Welcome to Nazar" --timeout 10
  shot dash-onboarding
  # The middle of the row, right of the name.
  before=$(ticked "OpenAI"); ax click "OpenAI"
  for _ in 1 2 3 4 5 6; do after=$(ticked "OpenAI"); [[ "$after" != "$before" ]] && break; sleep 0.5; done
  echo "OpenAI: $before, then $after"
  # `set -e` in macOS's bash 3.2 ignores a failed `[[`.
  [[ "$after" != "$before" ]] || return 1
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
  check_rarely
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
reopen() {
  open "${N%/.claude/*}/.verify/DerivedData/Build/Products/Debug/Nazar.app"
  ax wait "Settings and more"
}
about() {
  ax key escape; ax gone "Settings and more"
  ax statusitem --right; ax press "About Nazar"; ax wait "Version " --contains
  shot dash-about
  ax key cmd-w; ax gone "Version " --contains
}
filter() {
  open_panel
  ax wait service-row-github --timeout 30
  ax type "zzz"; ax gone service-row-github
  ax key escape; ax wait service-row-github
}
collapse() {
  open_panel
  row "Simulate Major Outage"; ax wait "GitHub, Major Outage" --contains
  ax click service-row-github; ax wait incident-ignore
  ax press active-incidents; ax gone incident-ignore
  shot dash-collapse
  ax press active-incidents; ax wait incident-ignore
  # Closing the panel opens the list again.
  ax press active-incidents; ax gone incident-ignore
  ax key escape; ax gone detail-back
  ax statusitem; ax wait incident-ignore
  ax press detail-back
  recover
}
detail() {
  open_panel
  ax click service-row-github
  ax wait detail-view-status-page
  shot dash-detail
  ax press detail-back; ax wait service-row-github
}
detail_filter() {
  open_panel
  ax click service-row-github; ax wait detail-filter
  ax focus detail-filter; ax type "zzz"; ax wait "No matching components"; ax wait "All (0)"
  ax key escape; ax gone "No matching components"
  ax press detail-back; ax wait service-row-github
}
add_from_panel() {
  open_panel
  # The field has focus when the panel opens, but not after its menus were used.
  ax focus dashboard-filter; ax type "stripe"
  ax wait "Add Stripe, " --contains
  shot dash-add
  ax press "Add Stripe, " --contains
  ax wait "Stripe, Added" --contains; ax wait "Undoes adding Stripe"
  shot dash-added
  ax press "Stripe, Added" --contains; ax wait "Add Stripe, " --contains
  ax press "Add Stripe, " --contains; ax wait "Stripe, Added" --contains
  ax key escape
  ax wait service-row-stripe --timeout 30
}
top() { ax find "$1" | sed -E 's/.*@[0-9]+,([0-9]+) .*/\1/'; }
above() {
  for _ in $(seq 10); do (( $(top "$1") < $(top "$2") )) && return; sleep 0.3; done
  echo "$1 is not above $2" >&2; return 1
}
sort_rows() {
  open_panel
  ax rightclick service-row-stripe; ax press "Simulate Major Outage"
  ax wait "Stripe, Major Outage" --contains
  ax press "Sort"; ax press "Name (A–Z)"; ax wait "Sorted by name (A–Z)"
  above service-row-github service-row-stripe
  ax press "Sort"; ax press "Status (Issues First)"; ax wait "Sorted by status, issues first"
  above service-row-stripe service-row-github
}
remove_from_panel() {
  open_panel
  ax rightclick service-row-stripe; ax press "Remove Stripe"
  ax gone service-row-stripe; ax wait "Removed Stripe"
  shot dash-remove
  ax press "Undo removing Stripe"; ax wait service-row-stripe; ax gone "Removed Stripe"
  ax rightclick service-row-stripe; ax press "Remove Stripe"; ax gone service-row-stripe
  ax key escape; open_panel; ax gone "Removed Stripe"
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
  row "Clear Recovered"
  ax wait "GitHub, Operational" --contains
}
issues_only() {
  open_panel
  row "Reset to Operational"
  ax press "Show issues only"; ax wait "No issues right now."
  shot dash-issues
  ax press "Show all services"; ax wait service-row-github
}
ignore() {
  open_panel
  row "Simulate Major Outage"; ax wait "GitHub, Major Outage" --contains
  ax click service-row-github
  ax press incident-ignore; ax wait ignored-incidents; ax wait detail-updated
  ax press ignored-incidents; ax wait incident-stop-ignoring
  shot dash-ignore
  ax press incident-stop-ignoring; ax wait incident-ignore
  ax press detail-back
  recover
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
  ax wait "Browse Catalog"
  open_settings_tab "Preferences" "28-day strip"
  ax find "Check for Updates…" | tee /dev/stderr | grep -q disabled
  open_settings_tab "Help" "How It Works"
  ax find "Check for Updates…" | tee /dev/stderr | grep -q disabled
}
custom_cancel() {
  open_settings_tab "Your Services" "Browse Catalog"
  ax press "Add Custom..."; ax wait "Add Custom Service"
  ax press "Statuspage or incident.io"; ax press "RSS or Atom feed"
  ax wait "Enter the full address of the feed."
  shot custom-type
  ax focus custom-service-name; ax type "Copy"
  ax focus custom-service-url; ax type "https://www.githubstatus.com"
  ax wait "A service with this URL is already being monitored"
  ax find "Add" | tee /dev/stderr | grep -q disabled
  shot custom-duplicate
  ax press "Cancel"; ax gone "Add Custom Service"
  ax find "(1)"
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
  # The center of the row is empty space.
  ax click catalog-toggle-github
  ax wait "0 monitoring"
  ax key cmd-w
  open_panel
  ax gone service-row-github
  shot cat-remove
}
category() {
  gear "Browse Catalog"; ax wait "Service Catalog"
  # The search text stays from the last visit, and it hides the category menu.
  ax press "Clear"
  ax press "All Categories (" --contains; ax press "Suggested for You"
  ax press "Scan Apps"; ax wait "Rescan"
  # Which services it suggests depends on the Mac. One that is ticked stays until Rescan.
  if ax wait "No more suggestions" --contains --timeout 2; then
    echo "no installed app matches, so nothing to tick"
    shot cat-scan
    return
  fi
  suggested=$(ax dump | awk 'match($0, /catalog-toggle-[a-z0-9-]+/) && !n++ { print substr($0, RSTART, RLENGTH) }')
  [[ -n "$suggested" ]] || return 1
  ax press "$suggested"; ax wait "1 monitoring"
  shot cat-scan
  ax press "$suggested"; ax wait "0 monitoring"
}
services_tab() {
  open_settings_tab "Your Services" "Browse Catalog"
  ax press "Mute Example"; ax wait "Unmute Example"; ax press "Unmute Example"; ax wait "Mute Example"
  ax press "1m"; ax press "5m"; ax gone "1m"; ax find "5m"
  shot set-services
  ax press "Remove Example"; ax wait "Removed for good when you close Settings"
  shot set-remove
  ax press "Undo removing Example"; ax wait "Remove Example"
  ax press "Remove Example"; ax wait "Undo removing Example"
  ax key cmd-w; gear "Settings…"; ax wait "No services added"
}
preferences() {
  gear "Settings…"
  open_settings_tab "Preferences" "28-day strip"
  ax press "28-day strip"
  ax find "Send notifications on status changes"
  shot set-preferences
  ax key cmd-w
  open_panel; ax gone "in 28 days" --contains
  gear "Settings…"
  open_settings_tab "Preferences" "28-day strip"
  ax press "28-day strip"
  ax key cmd-w
  open_panel; ax wait "in 28 days" --contains
}
feedback() {
  open_settings_tab "Feedback" "Send Feedback"
  ax find "Submit" | tee /dev/stderr | grep -q disabled
  ax focus "Title"; ax type "Test"
  ax find "Submit" | tee /dev/stderr | grep -qv disabled
  shot set-feedback
}
aws_areas() {
  open_settings_tab "Catalog" "Service Catalog"
  ax focus catalog-search; ax key cmd-a; ax type "aws"
  ax press catalog-toggle-aws-eu; ax press catalog-toggle-aws-ap; ax wait "2 monitoring"
  ax press catalog-toggle-aws; ax wait "1 monitoring"
  ax find catalog-toggle-aws-eu | tee /dev/stderr | grep -q disabled
  shot aws-included
  ax press catalog-toggle-aws; ax wait "2 monitoring"
  ax key cmd-w
}
aws_detail() {
  open_panel
  ax click service-row-aws-eu
  ax wait aws-region-eu-west-1 --timeout 30
  shot aws-detail
  # An open event can open the region before the press.
  if ax find aws-region-eu-west-1 | grep -q Collapsed; then ax press aws-region-eu-west-1; fi
  ax wait "API Gateway" --contains
  shot aws-region
  ax focus detail-filter; ax type "frankfurt"
  ax wait aws-region-eu-central-1; ax gone aws-region-eu-west-1
  ax key escape
  ax press detail-back
}
pick() {
  "$N" quit; "$N" launch --fresh
  ax wait "Welcome to Nazar" --timeout 10
  shot dash-pick
  ax wait "Select None" --timeout 1 && ax press "Select None"
  ax press "OpenAI"; ax press "Watch 1 Service"
  ax wait service-row-openai --timeout 30
}
# notification_center on|off: GitHub's Mac image turns it off.
notification_center() {
  local user agent label
  user=gui/$(id -u)
  for agent in /System/Library/LaunchAgents/com.apple.{usernoted,notificationcenterui}*.plist; do
    label=$(/usr/libexec/PlistBuddy -c 'Print :Label' "$agent")
    if [[ "$1" == off ]]; then launchctl disable "$user/$label"; launchctl bootout "$user/$label" || true; continue; fi
    launchctl enable "$user/$label"
    launchctl bootstrap "$user" "$agent" 2>/dev/null || true
    launchctl kickstart -k "$user/$label" || true
  done
  sleep 4
}
outage_with_panel_closed() {
  open_panel; ax rightclick service-row-openai; ax press "Simulate Major Outage"
  ax wait "OpenAI, Major Outage" --contains
  ax key escape; ax gone "Settings and more"
}
notify() {
  notification_center on
  pick
  ax notice "Nazar" Allow
  check_rarely
  outage="OpenAI: Major Outage"
  outage_with_panel_closed
  shot alert-notify
  # Nazar is in front here, so macOS asks it before it shows a banner. When that takes too long
  # (29 ms once), macOS only files the notification in its history. So try twice.
  ax notice "$outage" || {
    echo "no banner the first time; trying again"
    open_panel; ax rightclick service-row-openai; ax press "Reset to Operational"
    ax gone "OpenAI, Major Outage" --contains
    outage_with_panel_closed
    ax notice "$outage"
  }
  ax wait detail-view-status-page; ax find "OpenAI"
  shot alert-open
  ax press detail-back
  ax rightclick service-row-openai; ax press "Reset to Operational"
  ax notice "OpenAI: Operational"
  ax wait detail-back; ax press detail-back
  ax rightclick service-row-openai; ax press "Mute Notifications"
  ax wait ", muted" --contains
  ax rightclick service-row-openai; ax press "Simulate Major Outage"
  ax wait "OpenAI, Major Outage" --contains
  if said=$(ax notice "$outage" --timeout 5 2>&1) || [[ "$said" != "no notification contains"* ]]; then
    echo "a muted service posted a notification: $said" >&2; return 1
  fi
  ax rightclick service-row-openai; ax press "Reset to Operational"
  ax gone "OpenAI, Major Outage" --contains
  ax rightclick service-row-openai; ax press "Unmute Notifications"
  ax gone ", muted" --contains
  ax rightclick service-row-openai; ax press "Simulate Major Outage"
  ax notice "$outage"
}

trap '"$N" clean' EXIT
# First, because macOS asks about notifications once: adding a service while Notification Center is off uses that up.
# Off again afterwards, so no notification covers what the other journeys click.
if [[ -n "${GITHUB_ACTIONS:-}" ]]; then
  check alert-notify notify
  notification_center off; "$N" quit
else
  echo "SKIP alert-notify: GitHub Actions only"
fi
"$N" launch --fresh || exit 1
"$N" doctor || exit 1
check dash-onboarding onboarding
check cat-add catalog_add
check cat-persist persist
check dash-toggle toggle
check dash-reopen reopen
check dash-about about
check dash-filter filter
check dash-detail detail
check dash-detail-filter detail_filter
check dash-add add_from_panel
check dash-sort sort_rows
check dash-remove remove_from_panel
check dash-refresh refresh
check alert-row outage
check alert-recover recover
check dash-issues issues_only
check dash-collapse collapse
check dash-ignore ignore
check set-preferences preferences
check alert-mute mute
check upd-menu context_menu
check custom-cancel custom_cancel
check custom-accept custom
check cat-remove catalog_remove
check cat-scan category
check set-services services_tab
check set-feedback feedback
check aws-areas aws_areas
check aws-detail aws_detail
check dash-pick pick
echo "evidence: $("$N" evidence)"
exit $failed
