# Outage alerts

When a monitored service changes status, Nazar updates the service row, changes the menu bar icon, changes the icon tooltip to the words in the panel footer (`Nazar — 1 issue`), and posts a macOS notification (unless the service is muted or notifications are off). Clicking the notification opens the panel on that service.

## Sub-features

- `alert-row` the row label changes to `<Name>, Degraded` / `<Name>, Major Outage`. **[scripted]**
- `alert-icon` the menu bar icon tooltip changes from `Nazar — All operational` to `Nazar — 1 issue`, and to `Nazar — 1 muted issue` while the service is muted. Driven by the `alert-row` journey.
- `alert-notify` a notification is posted for the outage and for the recovery. **[scripted]**, on GitHub Actions only
- `alert-open` clicking the notification opens the panel on that service's detail view. Driven by the `alert-notify` journey.
- `alert-mute` a muted service still changes its row, but not the icon. The footer and tooltip say `1 muted issue`, and no notification is posted. **[scripted]**; the `alert-notify` journey checks that no notification comes
- `alert-recover` `Reset to Operational` returns the icon and tooltip to normal, shows a `Recovered` badge on the row, and notifies the recovery. The badge goes when the user clicks it, picks `Clear Recovered` from the right-click menu, or 5 minutes after the panel showed it. **[scripted]** through the menu

## How to get to it (user POV)

- Happens on its own when a real status page reports an incident.
- Debug builds only: right-click a row > `Simulate Degraded`, `Simulate Major Outage`, `Reset to Operational`.

## Driving it with nazar-app.sh

Preconditions:

- GitHub monitored (see [app-catalog.md](app-catalog.md)), panel open.
- The row shows a real status. The first status of a service never notifies, so simulate only after a poll has finished.
- For `alert-notify` and `alert-open`: Notification Center runs and Nazar may notify. GitHub's Mac image turns Notification Center off; `notification_center on` in `app-journeys.sh` turns it on. Turn it on before the first launch that adds a service: macOS asks once, after the first service is added, and `ax notice "Nazar" Allow` presses Allow. On a person's Mac, they press Allow and click the notification themselves.

- **Degrade.** Run `ax rightclick "service-row-github"`, `ax press "Simulate Major Outage"`. `ax wait "GitHub, Major Outage" --contains` passes. `log "Simulated status"` shows a line. `shot alert-outage`.
- **Icon tooltip.** `ax wait "Nazar — 1 issue"` passes (it matches the icon's tooltip).
- **Notification.** Close the panel. Run `ax notice "GitHub: Major Outage"`: it finds the notification and presses it, and `ax wait detail-view-status-page` passes. The app logs only failures: `Not posting notification for <name>: authorization denied`, `Failed to deliver notification for <name>`, or `Notification suppressed (disabled in preferences)`. No line at all is not proof that one appeared.
- **Recover.** Right-click the row again, `ax press "Reset to Operational"`. `ax wait "GitHub, Recovered" --contains` passes and the tooltip reads `Nazar — All operational`. Right-click, `ax press "Clear Recovered"`: the label starts with `GitHub, Operational`.
- **Mute.** Right-click > `Mute Notifications`. Wait for the label to gain `, muted` before the next step. Then with an outage simulated, the tooltip reads `Nazar — 1 muted issue`. `Unmute Notifications` brings back `Nazar — 1 issue`. No notification comes: `ax notice "GitHub: Major Outage" --timeout 5` fails.

## Gotchas

- Simulation only edits the in-memory snapshot. The next real poll overwrites it, and can post a recovery notification of its own. A new service is polled every minute, so set its interval to `15m` first (Settings > `Your Services` > `1m`).
- Simulated changes do not go through backoff or the real parser. They prove the alert path, not that a real incident is detected. Parser coverage lives in `StatusMonitorTests`.
- Release builds do not have the simulate items.
- After `Simulate…`, Nazar is in front, so macOS asks it before it shows the banner. When that takes too long, macOS files the notification in its history and shows no banner: simulate again. The app logs nothing about it.
- `ax notice` presses the first notification that contains the text, whichever app posted it.
- Right after a right-click menu closes, Escape can go to the menu. Wait for the row to change before you press it.
