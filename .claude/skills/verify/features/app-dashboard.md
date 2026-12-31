# First run and the dashboard panel

Nazar lives in the menu bar. Clicking its icon opens a floating panel listing the monitored services and their status. On first launch the panel opens by itself with a picker of suggested services.

## Sub-features

- `dash-onboarding` the panel opens by itself on first launch with `Welcome to Nazar` and a checkbox per suggested service. A click anywhere on a row toggles it, and the row under the pointer turns blue, with the pointing hand. **[scripted]**, except the blue
- `dash-pick` checking services and pressing `Watch <N> Services` adds them and shows the list. Services that match installed apps start checked. **[scripted]**, except the preselection
- `dash-browse` `Browse all <N>+ services` (`onboarding-browse`) opens `Nazar Settings` on the Catalog tab and closes the panel. Driven by the `dash-onboarding` journey.
- `dash-toggle` a left click on the menu bar icon opens the panel, and a second click or Escape closes it. **[scripted]**
- `dash-list` each monitored service is one row (`service-row-<catalogId>`) labelled `<Name>, <Status>`, then the affected region, `, muted`, ignored incidents, and the history summary when they apply. The footer shows `All operational`, `Offline`, or counts of issues, muted issues, maintenance, and unreachable services.
- `dash-motion` a row whose status changes shows the new symbol and label, then slides to its new place; every row waits while the mouse button is down or the pointer moves over the panel. With more than 20 services, before macOS 27, the row moves without a slide. The footer's dot draws a check for about 2 seconds when a recovery leaves everything working. If the panel was closed, it plays when the panel next opens on the list; opening on a service's detail view counts as having seen the recovery. The history bars draw in from the left the first time the panel shows them after launch. With Reduce Motion on, nothing is animated. Film it with `status-changes` (see "Show a change to a person" in SKILL.md).
- `dash-filter` typing in `Filter or add a service…` (`dashboard-filter`) narrows the rows; Escape clears the text. **[scripted]**
- `dash-add` the same field offers catalog services under `Add from Catalog`, and `Suggest “<text>” for the catalog` when nothing matches. A click anywhere on a row adds the service, and the row under the pointer turns blue, with the pointing hand. The added row stays in place with `Added`, the service's status, and `Undo`, until the text changes or the panel closes. **[scripted]**, except the suggestion and the clicks beside the button
- `dash-issues` `Show issues only` hides healthy services and says `No issues right now.` when there are none. **[scripted]**
- `dash-sort` `Sort` offers `Status (Issues First)` and `Name (A–Z)`. **[scripted]**
- `dash-remove` right-click > `Remove <Name>` removes the service at once. The footer keeps the status and offers `Undo` in place of the update time until the panel closes. A removed custom service can still be undone in Settings > `Your Services`. **[scripted]**
- `dash-detail` clicking a row opens its detail view (`detail-view-status-page`, and `detail-filter` when the page has components); `detail-back` returns. The footer says when the page was last read (`detail-updated`): `Updated …`, `Last updated …` after a failed check, or `Never updated`. **[scripted]**
- `dash-detail-filter` typing in `detail-filter` narrows the components, and Escape clears it. `All (<N>)` and `Issues (<N>)` count what each would list, with the search applied. `Issues` is preselected when something is wrong. **[scripted]**, except the preselection
- `dash-ignore` an open incident has an `Ignore` button (`incident-ignore`), which shows the pointing hand, as `Stop Ignoring` and `View Incident` do. Ignored incidents move to `Ignored Incidents` (`ignored-incidents`) and stop counting. **[scripted]**
- `dash-collapse` `Active Incidents (<N>)` (`active-incidents`) closes and opens the list of incidents. A closed list opens again when an incident joins or gets worse, when the panel closes, and when a notification opens the service. **[scripted]**, except a new or worse incident and the notification
- `dash-view-incident` an opened incident has `View Incident` (`incident-view`), which opens its own page in the browser. Only on Statuspage, incident.io, Better Stack, Instatus, and Status.io pages, and never on a simulated incident. Press it only on a GitHub Actions Mac.
- `dash-refresh` `Settings and more` > `Refresh Now` (or Cmd-R while the panel is open) polls again. **[scripted]**, except Cmd-R
- `dash-reopen` opening Nazar again from Finder, Spotlight, or Launchpad shows the panel. **[scripted]**
- `dash-about` `About Nazar` in the icon's right-click menu shows the version. **[scripted]**
- `dash-report` `Suggest a Service…` and `Report Wrong Service Info…` in the gear menu, and `Report Broken Page…` in the detail view of a service that cannot be read, open the matching GitHub issue form in the browser. Press them only on a GitHub Actions Mac.

## How to get to it (user POV)

- First launch of the app (no saved services).
- Left-click the Nazar menu bar icon.
- Open Nazar again while it runs.
- Click a macOS notification for an outage (opens the panel on that service; see [app-outage-alert.md](app-outage-alert.md)).

## Driving it with nazar-app.sh

Preconditions:

- Baseline: `launch --fresh`, `doctor` passes.
- For `dash-list`, `dash-filter`, `dash-detail`, `dash-refresh`: GitHub added through [app-catalog.md](app-catalog.md).

- **Onboarding.** Launch fresh. Run `$S/nazar-app.sh ax wait "Welcome to Nazar" --timeout 5` at once: any click elsewhere closes the panel. `shot onboarding`.
- **Pick.** Run `ax press "Select None"` if it exists (services that match installed apps start checked), `ax press "OpenAI"`, `ax press "Watch 1 Service"`, then `ax wait "service-row-openai" --timeout 30`.
- **Browse Catalog.** Run `ax press "onboarding-browse"`, then `ax wait "Service Catalog"`. Settings is open on Catalog and the panel is gone.
- **Toggle.** Close Settings (`ax key cmd-w`). Run `ax statusitem && ax wait "Settings and more" --timeout 3` (not `"Nazar"`, which matches the app itself). Run `ax key escape`, then `ax gone "Settings and more"`. Repeat with a second `ax statusitem` in place of Escape.
- **Reopen.** With the panel closed, run `open .verify/DerivedData/Build/Products/Debug/Nazar.app`; `ax wait "Settings and more"` passes.
- **About.** Run `ax statusitem --right`, `ax press "About Nazar"`, `ax wait "Version " --contains`, `ax key cmd-w`.
- **List.** With GitHub monitored, open the panel and run `ax wait "service-row-github" --timeout 20`, then `ax find "GitHub, " --contains` and quote the status. `GitHub, Unavailable` means the poll failed; check `log "Poll"`. `shot dash-list`.
- **Filter.** The field has focus when the panel opens, but not after the sort or gear menu was used; then run `ax focus dashboard-filter` first. Run `ax type "zzz"`, `ax gone "service-row-github"`, `ax key escape`; the row comes back.
- **Add and remove.** Type `stripe`, run `ax press "Add Stripe, " --contains`, `ax wait "Stripe, Added" --contains`, `ax key escape`, `ax wait service-row-stripe --timeout 30`. Run `ax rightclick service-row-stripe`, `ax press "Remove Stripe"`, `ax wait "Removed Stripe"`; the row goes. `ax press "Undo removing Stripe"` brings it back.
- **Undo an add.** Before that Escape, `ax press "Stripe, Added" --contains` presses `Undo`, and `ax wait "Add Stripe, " --contains` passes. To test a click beside the button, use `ax click "Add Stripe, " --contains`. A double-click on either button acts once: `ax doubleclick "Add Stripe, " --contains --offset 165,0`.
- **Issues only and sort.** Right after `Reset to Operational`, `ax press "Show issues only"` shows `No issues right now.`; `ax press "Show all services"` brings the rows back. Run `ax press "Sort"`, `ax press "Name (A–Z)"`, `ax wait "Sorted by name (A–Z)"`.
- **Detail.** Run `ax click "service-row-github"`. `ax wait "detail-view-status-page"` passes. `shot dash-detail`. `ax press "detail-back"` returns to the list.
- **Refresh.** Run `ax press "Settings and more"`, then `ax press "Refresh Now"`. `log "Manual refresh triggered"` shows a new line. Cmd-R polls too, but writes no line.
- **Collapse.** With an incident open in the detail view, run `ax press active-incidents`; `ax gone incident-ignore` passes. Press it again and `ax wait incident-ignore` passes. Close the list, close the panel (`ax key escape`), and open it (`ax statusitem`): the list is open again.
- **View Incident.** Needs a real open incident. Fauna's page has kept one open since 2025: add `Fauna` from the panel's filter, run `ax click service-row-fauna`, `ax press incident-view`. The browser opens `/incidents/<id>` on that page. Its `Issues` choice is preselected too.
- **Ignore.** Needs a service with an open incident; `Simulate Major Outage` makes one. Open the service and run `ax press incident-ignore`. `ax wait ignored-incidents` passes. Press it, and `ax wait incident-stop-ignoring` passes.

## Gotchas

- When a label here fails, `StatusMonitorUITests` has the one that works.
- The panel closes on any click outside it, including a click on the user's own Nazar icon. Do not touch the mouse.
- The verify icon and the user's icon look the same. `ax statusitem` always picks the verify app's by PID.
- Adding the first service shows a macOS notification permission prompt for the verify bundle. Leave it; it does not block the panel. GitHub's Macs show it only after `notifications_on` (see [app-outage-alert.md](app-outage-alert.md)).
- The row label changes with status and mute state. Match the identifier when status does not matter.
