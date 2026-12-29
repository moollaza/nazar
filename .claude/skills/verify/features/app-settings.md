# Settings: services, preferences, feedback, help

The Settings window has five sidebar tabs. This file covers what [app-catalog.md](app-catalog.md) and [app-custom-service.md](app-custom-service.md) leave out: managing the monitored services, the preferences, the feedback form, and the help page.

## Sub-features

- `set-services` the `Your Services` tab lists each monitored service with its poll interval (`30s`, `1m`, `2m`, `5m`, `15m`), a mute button (`Mute <Name>` or `Unmute <Name>`), and a remove button (`Remove <Name>`). **[scripted]**
- `set-remove` removing a service acts at once. Its row stays in place, in grey, with `Undo` (`Undo removing <Name>`) until Settings closes; `Undo` brings back its interval, mute, and ignored incidents. A custom service's row says `Removed for good when you close Settings`. A double-click acts once. **[scripted]**
- `set-preferences` turning off `28-day strip` removes the history bars from the dashboard rows, and turning it on brings them back. **[scripted]**
- `set-incident-free` `Incident-free %` (off by default) adds the percentage to the rows.
- `set-login` `Launch at Login` registers the app as a login item.
- `set-notify` `Send notifications on status changes` stops outage notifications. When the user turned Nazar's notifications off in macOS, a warning and `Open Notification Settings` take its place. Before macOS has asked, the switch shows.
- `set-feedback` `Submit` stays disabled until there is a title. It then opens a filled-in GitHub issue in the browser and shows `Thanks for your feedback!`. **[scripted]**, except pressing `Submit`
- `set-help` the version, `How It Works`, and links to the repository and the issue forms. The `upd-menu` journey opens the tab, but does not check the version or press the links.

## How to get to it (user POV)

- Dashboard panel > `Settings and more` > `Settings…`, or the menu bar icon's right-click menu > `Settings…`. Both open `Your Services`.
- `Send Feedback…` in either menu opens `Feedback`.

## Driving it with nazar-app.sh

Preconditions:

- Baseline, with one service monitored whose page publishes history (GitHub, through [app-catalog.md](app-catalog.md)).

- **History bars.** Run `ax click "Preferences"`, `ax press "28-day strip"`, `ax key cmd-w`, and open the panel. `ax gone "in 28 days" --contains` passes. Turn it on again and the text is back in the row's label.
- **Services.** Run `ax press "Mute GitHub"`, `ax wait "Unmute GitHub"`, `ax press "Unmute GitHub"`. Run `ax press "1m"`, `ax press "5m"`, `ax gone "1m"`. `shot set-services`.
- **Remove.** Run `ax press "Remove GitHub"`, `ax wait "Undo removing GitHub"`, `ax press "Undo removing GitHub"`, `ax wait "Remove GitHub"`. Remove it again, close Settings with `ax key cmd-w`, and open it: `ax wait "No services added"`.
- **Feedback.** Run `ax click "Feedback"`. `ax find "Submit"` shows `[disabled]`. Run `ax focus "Title"`, `ax type "Test"`, and `[disabled]` is gone. `Submit` opens the browser, so press it only on a GitHub Actions Mac.
- **Help.** Run `ax click "Help"`, `ax wait "How It Works"`, `ax find "Version " --contains`.

## Gotchas

- After `ax press "5m"`, `ax wait "5m"` also matches the menu item while the menu closes. Wait for the old value to go.
- `set-login` changes the login items of the Mac that runs it. Do not press it on a person's Mac.
- The permission is read when the tab opens and when Nazar comes to the front.
