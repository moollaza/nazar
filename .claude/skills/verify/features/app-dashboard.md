# First run and the dashboard panel

Nazar lives in the menu bar. Clicking its icon opens a floating panel listing the monitored services and their status. On first launch the panel opens by itself with a picker of suggested services.

## Sub-features

- `dash-onboarding` the panel opens by itself on first launch with `Welcome to Nazar` and a checkbox per suggested service. **[scripted]**
- `dash-pick` checking services and pressing `Watch <N> Services` adds them and shows the list.
- `dash-browse` `Browse all <N>+ services` (`onboarding-browse`) opens `Nazar Settings` on the Catalog tab and closes the panel. Driven by the `dash-onboarding` journey.
- `dash-toggle` a left click on the menu bar icon opens the panel, and a second click or Escape closes it. **[scripted]**
- `dash-list` each monitored service is one row (`service-row-<catalogId>`) labelled `<Name>, <Status>`, and the footer shows `All operational` or a count such as `1 issue`.
- `dash-filter` typing in `Filter or add a service…` (`dashboard-filter`) narrows the rows; Escape clears the text. **[scripted]**
- `dash-detail` clicking a row opens its detail view (`detail-view-status-page`, `Filter components...`); `detail-back` returns. **[scripted]**
- `dash-refresh` `Settings and more` > `Refresh Now` (or Cmd-R while the panel is open) polls again. **[scripted]**

## How to get to it (user POV)

- First launch of the app (no saved services).
- Left-click the Nazar menu bar icon.
- Click a macOS notification for an outage (opens the panel on that service; see [app-outage-alert.md](app-outage-alert.md)).

## Driving it with nazar-app.sh

Preconditions:

- Baseline: `launch --fresh`, `doctor` passes.
- For `dash-list`, `dash-filter`, `dash-detail`, `dash-refresh`: GitHub added through [app-catalog.md](app-catalog.md).

- **Onboarding.** Launch fresh. Run `$S/nazar-app.sh ax wait "Welcome to Nazar" --timeout 5` at once: any click elsewhere closes the panel. `shot onboarding`.
- **Pick.** Run `ax press "Select None"` if it exists (services that match installed apps start checked), `ax press "OpenAI"`, `ax press "Watch 1 Service"`, then `ax wait "service-row-openai" --timeout 30`.
- **Browse Catalog.** Run `ax press "onboarding-browse"`, then `ax wait "Service Catalog"`. Settings is open on Catalog and the panel is gone.
- **Toggle.** Close Settings (`ax key cmd-w`). Run `ax statusitem && ax wait "Settings and more" --timeout 3` (not `"Nazar"`, which matches the app itself). Run `ax key escape`, then `ax gone "Settings and more"`. Repeat with a second `ax statusitem` in place of Escape.
- **List.** With GitHub monitored, open the panel and run `ax wait "service-row-github" --timeout 20`, then `ax find "GitHub, " --contains` and quote the status. `GitHub, Unavailable` means the poll failed; check `log "Poll"`. `shot dash-list`.
- **Filter.** The field has focus when the panel opens. Run `ax type "zzz"`, `ax gone "service-row-github"`, `ax key escape`; the row comes back.
- **Detail.** Run `ax click "service-row-github"`. `ax wait "detail-view-status-page"` passes. `shot dash-detail`. `ax press "detail-back"` returns to the list.
- **Refresh.** Run `ax press "Settings and more"`, then `ax press "Refresh Now"`. `log "Manual refresh triggered"` shows a new line.

## Gotchas

- When a label here fails, `StatusMonitorUITests` has the one that works.
- The panel closes on any click outside it, including a click on the user's own Nazar icon. Do not touch the mouse.
- The verify icon and the user's icon look the same. `ax statusitem` always picks the verify app's by PID.
- Adding the first service shows a macOS notification permission prompt for the verify bundle. Leave it; it does not block the panel.
- The row label changes with status and mute state. Match the identifier when status does not matter.
