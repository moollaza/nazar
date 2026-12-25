# Outage alerts

When a monitored service changes status, Nazar updates the service row, changes the menu bar icon, changes the icon tooltip to the words in the panel footer (`Nazar — 1 issue`), and posts a macOS notification (unless the service is muted or notifications are off). Clicking the notification opens the panel on that service.

## Sub-features

- `alert-row` the row label changes to `<Name>, Degraded` / `<Name>, Major Outage`. **[scripted]**
- `alert-icon` the menu bar icon tooltip changes from `Nazar — All operational` to `Nazar — 1 issue`, and to `Nazar — 1 muted issue` while the service is muted. Driven by the `alert-row` journey.
- `alert-notify` a notification is posted for the change.
- `alert-mute` a muted service changes status without a notification. The script checks only that muting and unmuting change the label.
- `alert-recover` `Reset to Operational` returns the icon and tooltip to normal, shows `Recovered` on the row, and notifies the recovery. **[scripted]**, except the notification

## How to get to it (user POV)

- Happens on its own when a real status page reports an incident.
- Debug builds only: right-click a row > `Simulate Degraded`, `Simulate Major Outage`, `Reset to Operational`.

## Driving it with nazar-app.sh

Preconditions:

- GitHub monitored (see [app-catalog.md](app-catalog.md)), panel open.
- For `alert-notify`: the verify bundle has notification permission (a person clicks Allow on the first-run prompt, or in System Settings > Notifications > Nazar).

- **Degrade.** Run `ax rightclick "service-row-github"`, `ax press "Simulate Major Outage"`. `ax wait "GitHub, Major Outage" --contains` passes. `log "Simulated status"` shows a line. `shot alert-outage`.
- **Icon tooltip.** `ax wait "Nazar — 1 issue"` passes (it matches the icon's tooltip).
- **Notification.** With permission, the full-screen shot shows the banner. Without it, the log shows `Not posting notification … authorization denied`: report `alert-notify` as not verified, not as passed.
- **Recover.** Right-click the row again, `ax press "Reset to Operational"`. The label reads `GitHub, Recovered`, then `Operational` once the badge is cleared, and the tooltip reads `Nazar — All operational`.
- **Mute.** Right-click > `Mute Notifications`. The label gains `, muted`. Simulate again: no notification and no new delivery line in the log.

## Gotchas

- Simulation only edits the in-memory snapshot. The next real poll (default interval) overwrites it, so check right after simulating.
- Simulated changes do not go through backoff or the real parser. They prove the alert path, not that a real incident is detected. Parser coverage lives in `StatusMonitorTests`.
- Release builds do not have the simulate items.
