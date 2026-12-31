# Add services from the catalog

The catalog lists every verified status page Nazar ships (`Resources/catalog.json`). The user searches it in Settings and ticks a checkbox to start monitoring a service. The choice persists across relaunches and shows in the dashboard panel.

## Sub-features

- `cat-open` Settings > `Catalog` shows `Service Catalog` with a count of available services.
- `cat-search` `catalog-search` narrows the list. It also matches status page addresses and AWS regions.
- `cat-category` with an empty search, a menu narrows the list to one category.
- `cat-add` ticking a service's checkbox adds it; `Your Services` tab count and the dashboard both show it. **[scripted]**
- `cat-row` a click anywhere on a row toggles its checkbox, and the row under the pointer turns light blue (the Mac's accent colour). A row that says `Included in Amazon Web Services` does neither. A click that only brings Settings to the front toggles nothing (macOS 15 and later). **[scripted]**, except the blue, a click on an included row, and the click from another app
- `cat-persist` the added service is still there after quit and relaunch. **[scripted]**
- `cat-remove` unticking removes it from the dashboard. **[scripted]**
- `cat-scan` category menu > `Suggested for You` > `Scan Apps` suggests services that match apps in /Applications. A service ticked there stays in the list until `Rescan` or another category. **[scripted]**, except its removal then
- `cat-hosted` a released Nazar reads the catalog from `usenazar.com/catalog/v1.json` at launch, every 6 hours, and on `Refresh Now`. **Not driven**: the verify build uses only the bundled catalog.

## How to get to it (user POV)

- First-run picker > `Browse all <N>+ services`.
- Dashboard panel > `Settings and more` > `Browse Catalog`.
- Dashboard panel > `Settings and more` > `Settings…` > sidebar `Catalog`.
- Menu bar icon right-click > `Settings…` > sidebar `Catalog`.
- Settings > `Your Services` > `Browse Catalog`, or `Add Services` while nothing is monitored.
- Without Settings: the panel's filter (`dash-add` in [app-dashboard.md](app-dashboard.md)).

## Driving it with nazar-app.sh

Preconditions:

- Baseline: `launch --fresh`, `doctor` passes. Network reaches `www.githubstatus.com`.

- **Open from the panel.** In one command (outside clicks close the panel): `ax statusitem && ax wait "Settings and more" --timeout 3 && ax press "Settings and more" && ax press "Settings…" && ax wait "Nazar Settings"`. Then `ax click "Catalog"`, `ax wait "Service Catalog"`. `shot settings`. (From onboarding, `ax press "onboarding-browse"` lands on Catalog directly.)
- **Search.** Run `ax focus "catalog-search"`, then `ax type "GitHub"`. `ax find "catalog-toggle-github"` passes. Do not use `ax find "GitHub"`: it matches the search field, whose value is now `GitHub`. `shot cat-search`.
- **Add.** Run `ax press "catalog-toggle-github"`. It prints `AXCheckBox … "1"`; `ax find "1 monitoring"` passes; `log "Added from catalog"` shows a line (the name is `<private>`). `shot cat-added`.
- **See it in the dashboard.** Close Settings (`ax key cmd-w`), run `ax statusitem`, `ax wait "service-row-github" --timeout 20`. `shot cat-dashboard`.
- **Persist.** Run `quit`, then `launch` (no `--fresh`), `ax statusitem`, `ax wait "service-row-github" --timeout 20`. Passing proves the provider list was saved. `shot cat-persist`.
- **Remove.** Back in Settings > Catalog, search `GitHub` again and `ax click "catalog-toggle-github"`, which clicks the empty middle of the row (value goes to `0`, and the count to `0 monitoring`; custom services are not counted). `log "Removed from catalog"` shows a line and the dashboard shows `Welcome to Nazar`.
- **Row hover.** Run `ax hover "catalog-toggle-github"`, then `shot cat-hover`. The row is light blue, with the pointing hand (only `.screen.png` can show the pointer).
- **Suggestions.** Clear the search (`ax press "Clear"`). Run `ax press "All Categories (" --contains`, `ax press "Suggested for You"`, `ax press "Scan Apps"`, `ax wait "Rescan"`. `shot cat-scan`. Press a suggestion's `catalog-toggle-<id>`: its row stays. Press `Rescan`: it goes.
- **Other entry points.** Repeat **Open** through `ax statusitem --right` > `ax press "Settings…"` and through `ax press "Browse Catalog"` on the Your Services tab.

## Gotchas

- `catalog-search` filters as you type; wait for the checkbox before pressing.
- Each checkbox has identifier `catalog-toggle-<catalog id>` and label `<Name>, <status page host>`; an AWS entry has its regions or `Included in Amazon Web Services` in place of the host (see [app-aws.md](app-aws.md)). The sidebar items are static text in rows: `click`, not `press`.
- The verify build is a Debug build, which uses only the bundled catalog. It never fetches the hosted one.
- The search text hides the category menu. It stays when Settings closes and reopens on `Catalog`, and goes when another tab opens.
- `Scan Apps` reads the real /Applications. Its result depends on the Mac; prove only that suggestions or `No more suggestions…` appear.
- Settings is a standalone NSWindow. Each entry point opens its own tab: `Settings…` lands on `Your Services` even when `Catalog` was open last.
- A provider is keyed by base URL plus its component ids, because the AWS areas share one address. Adding one that already exists is refused (`Refused to add duplicate provider` in the log).
