# Add a custom service

Users can monitor any supported status page that is not in the catalog by giving a name, an https URL, and a page type. Nazar refuses non-https or host-less URLs before adding.

## Sub-features

- `custom-open` Settings > `Your Services` > `Add Custom...` opens the `Add Custom Service` sheet.
- `custom-reject-http` an `http://` URL shows `URL must be a valid https:// address with a host` and disables `Add`. Driven by the `custom-accept` journey.
- `custom-duplicate` the address of a monitored service shows `A service with this URL is already being monitored` and disables `Add`. Driven by the `custom-cancel` journey.
- `custom-accept` an https status page URL enables `Add`; adding it creates a row that polls. **[scripted]**
- `custom-type` the `Type` menu lists every type a custom page can have, and the hint under it follows the choice. Driven by the `custom-cancel` journey.
- `custom-cancel` `Cancel` or Escape closes the sheet with nothing added. **[scripted]**, except Escape

## How to get to it (user POV)

- Settings > `Your Services` tab > `Add Custom...`.
- Dashboard panel > `Settings and more` > `Add Custom Status Page…` (opens that tab).
- Dashboard panel, with text in the filter > `Add a custom status page in Settings…` (opens that tab).

## Driving it with nazar-app.sh

Preconditions:

- Baseline, then Settings open on the Your Services tab (through the gear, or `launch --fresh -- -UITestOpenSettingsAt "Your Services"` when the entry point is not under test).

- **Open.** Run `ax press "Add Custom..."`, `ax wait "Add Custom Service"`.
- **Reject http.** Run `ax focus custom-service-name`, `ax type "Example"`, `ax focus custom-service-url`, `ax type "http://status.example.com"`. `ax wait "URL must be a valid https:// address with a host"` passes and `ax find "Add"` shows `[disabled]`. `shot custom-reject`.
- **Accept https.** Run `ax key cmd-a` and type a real page that is not monitored yet, for example `https://www.cloudflarestatus.com`. The message disappears and `Add` is enabled. Run `ax press "Suggest this service for the built-in catalog"` to untick it, then `ax press "Add"`. `log "Added provider"` shows a line; the row `service-row-<name>` appears with a status within 30 s.
- **Type.** Reopen the sheet. Run `ax press "Statuspage or incident.io"`, `ax press "RSS or Atom feed"`, `ax wait "Enter the full address of the feed."`.
- **Duplicate.** Type a name and the address of a monitored service. `ax wait "A service with this URL is already being monitored"` passes and `Add` is `[disabled]`.
- **Cancel.** Press `Cancel`. The count beside `Your Services` is unchanged.

## Gotchas

- `Suggest this service for the built-in catalog` starts ticked. With it on, `Add` also opens a GitHub issue form in the default browser.
- `status.example.com` is not a real status page. Use it only for validation; adding it yields `Unavailable`.
- Find the fields by identifier. `Name` and `URL` also match the labels beside them.
- The URL messages appear only once both fields have text.
