# App updates (Sparkle)

The DMG build of Nazar updates itself with Sparkle. It reads `https://usenazar.com/appcast.xml`, which redirects to the newest GitHub release's `appcast.xml`. The App Store build (`Nazar-MAS`) has no updater at all.

## Sub-features

- `upd-menu` right-click menu has `Check for Updates…` (or `Update Available…` after a background find) as its second item. **[scripted]**
- `upd-disabled-debug` in Debug builds the item is present and disabled (Sparkle never starts). Driven by the `upd-menu` journey, which checks the right-click menu, `Preferences`, and `Help`.
- `upd-redirect` `https://usenazar.com/appcast.xml` 302s to the latest release's `appcast.xml`, which is a signed appcast for a version at least the shipped one.
- `upd-install` an older release finds the new one, installs it, and relaunches into it. **[rehearsal]**
- `upd-gentle` the daily check finds an update while another app is in front: the title in the gear menu, Settings, and the right-click menu changes to `Update Available…`, and a notification appears. When notifications cannot show, Sparkle opens its window behind the other apps instead. **[rehearsal]**, for the title and the window
- `upd-mas` the `Nazar-MAS` product contains no Sparkle framework or feed keys.

## How to get to it (user POV)

- Menu bar icon right-click > `Check for Updates…`.
- Dashboard panel > `Settings and more` > `Check for Updates…`.
- Settings > `Preferences` or `Help` > `Check for Updates…`.
- Automatic: Sparkle's scheduled background check (daily).
- Clicking the `Nazar <version> is available` notification. It opens only the update window, not the panel.

## Driving it with nazar-app.sh

Preconditions:

- `upd-menu`, `upd-disabled-debug`: the normal Debug verify build.
- `upd-install`, `upd-gentle`: a GitHub Actions Mac. No signing keys: `$S/update-rehearsal.sh` updates a released Nazar to the newest release.
- An update to code that is not released yet needs the Developer ID identity and the Sparkle private key. They are in the maintainer's Keychain and in the `release` environment on GitHub, which runs only from `main` with approval.

- **Menu item.** Run `ax statusitem --right`, then `ax find "Check for Updates…"`. It exists and, in Debug, shows `[disabled]`. `shot upd-menu`. Close with `ax key escape`.
- **Redirect.** Run `curl -sI https://usenazar.com/appcast.xml`. From a GitHub Actions Mac this answers 403 (Cloudflare blocks `curl` there), so run it elsewhere. Status 302, `location:` is `https://github.com/moollaza/nazar/releases/latest/download/appcast.xml`. Then `curl -sL https://usenazar.com/appcast.xml | grep -E 'sparkle:(version|shortVersionString)|edSignature'` shows a version and an `edSignature`. A 404 after the redirect means no release has uploaded an appcast yet: report `upd-redirect` as failing.
- **Install.** In the temporary workflow, run `$S/update-rehearsal.sh` in a job of its own (it needs no `build`). It prints `PASS upd-manual`, `PASS upd-scheduled`, and `PASS upd-install: <old> to <new>`. An optional argument picks the old version. This proves the released updater and feed, not the changes on your branch.
- **Install unreleased code.** Follow U7 in `docs/plans/2026-09-12-0857-feat-sparkle-auto-updates-plan.md`: build an old Release app with a low `CURRENT_PROJECT_VERSION` and `SPARKLE_FEED_URL` pointed at a local feed, build the new DMG and appcast with `scripts/release.sh --skip-notarize`, point the `url` in the local appcast at the local DMG (the script writes the GitHub release address), serve both, run the old app from /Applications, press `Check for Updates…`, install. Proof: the relaunched app's `CFBundleVersion` (`/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' /Applications/Nazar.app/Contents/Info.plist`) is the new one, and `log show --last 10m --predicate 'process == "Nazar" OR process CONTAINS "Sparkle"'` has no sandbox or XPC denials.
- **MAS has no Sparkle.** Build `Nazar-MAS` (`xcodebuild -project StatusMonitor.xcodeproj -scheme Nazar-MAS -configuration Release -destination 'generic/platform=macOS' CODE_SIGNING_ALLOWED=NO build`), then `find <product>.app -name 'Sparkle*'` is empty and `PlistBuddy -c 'Print :SUFeedURL'` fails.

## Gotchas

- Both installs replace `/Applications/Nazar.app`. `update-rehearsal.sh` refuses to run outside GitHub Actions. Before U7 on a person's Mac, ask, and quit their Nazar first.
- Both use the real bundle ID (Sparkle's installer XPC service names derive from it), so it is not isolated like the Debug verify build.
- Plain-http local feeds may be blocked by App Transport Security. Serve over https or from a GitHub draft pre-release.
- `-UITestMode` wipes the defaults domain where Sparkle keeps `SULastCheckTime`. Do not pass it to a Release build under test.
