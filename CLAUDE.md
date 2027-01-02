# Nazar

macOS menu bar app that watches the services users depend on and alerts on outages. Open source under Apache-2.0.

## Tech Stack

- **App**: Swift 5.9+, SwiftUI, macOS 14+, `@Observable` (not `ObservableObject`)
- **Architecture**: Menu bar accessory (`LSUIElement=true`), no Dock icon, floating NSPanel (not NSPopover)
- **Persistence**: `UserDefaults` for provider list and preferences
- **Network**: `URLSession` for polling; sandboxed (`com.apple.security.network.client`)
- **Website**: Static HTML + Tailwind CSS v4, built by `npm run build:site` into `dist/` (never commit it) and served by a Cloudflare Worker with static assets at https://usenazar.com/. The build compiles `site.css`, writes the first catalog page into `index.html` for crawlers that skip JavaScript, generates `/services/`, and adds PostHog and Fathom to every page.
- **Website analytics**: every page uses both PostHog and Fathom. The build adds them from `website/scripts/analytics.partial.html`, so never put the tags in a page. Give new buttons and links worth counting a `data-fathom-event`, which reports to both
- **License**: Apache-2.0

## Repo Layout

```
StatusMonitor.xcodeproj   Xcode project
Models/                   Data models (Provider, CatalogEntry, Statuspage API types)
Views/                    SwiftUI views (Dashboard, Settings, Detail, Feedback)
Services/                 StatusManager, NotificationService, RSSParser
Resources/                catalog.json (verified service catalog)
scripts/                  Discovery, verification, and categorization tooling
website/                  Marketing site (deployed as the `nazar-site` Worker; see wrangler.jsonc)
docs/
  brainstorms/            Requirements docs
  plans/                  Implementation plans
```

## Build & Run

Open `StatusMonitor.xcodeproj` in Xcode and run the `StatusMonitor` scheme.

```bash
# Build from CLI (CI)
xcodebuild -project StatusMonitor.xcodeproj -scheme StatusMonitor -configuration Release build
```

## Key Conventions

- Use `@Observable` / `@Environment` (Swift 5.9 macro), not `ObservableObject`/`@StateObject`
- `StatusManager` is `@MainActor` — all snapshot mutations happen on main thread
- Dashboard uses a floating `NSPanel` (FloatingPanel class), NOT NSPopover (NSPopover has an arrow that can't be removed)
- Settings is a standalone `NSWindow` with `NSHostingController` — NOT the SwiftUI `Settings` scene (broken with `.accessory` policy)
- `@AppStorage` only in Views, never in `@Observable` classes (Apple bug causes infinite loops)
- Quiet text and icons use `.foregroundStyle(.secondaryText)`, not `.secondary`, which is under 4.5:1 in light mode. Placeholders keep the system color: a plain `TextField` prompt, or `.placeholderTextColor` where one has to be drawn
- Parser types: `statuspage` (Atlassian JSON API at `/api/v2/summary.json`), `rss` (generic RSS/Atom), `betterstack` (Better Stack JSON:API at `/index.json`), `instatus` (Instatus JSON at `/summary.json`), `datadog` (Datadog status page JSON at `/config.json`), `pagerduty` (PagerDuty status page JSON under `/api/`), `checkly` (Checkly JSON at `/api/v1/summary.json`), `livck` (LIVCK JSON at `/status.json`), `apple` (Apple System Status JSON/JSONP feed), `slack` (Slack status API), `statusio` (Status.io public API), and `aws` (one area of AWS, from the AWS feed)
- Two app targets share every source file: `StatusMonitor` (DMG, embeds Sparkle) and `Nazar-MAS` (App Store, no Sparkle) — add each new file to **both**, and wrap Sparkle code in `#if !MAS`
- Bundle ID: `com.moollapps.StatusMonitor`
- Catalog entries need a `platform` field matching their `type`: `atlassian` or `incident.io` for `statuspage`; `betterstack`, `instatus`, `datadog`, `pagerduty`, `checkly`, `livck`, `apple`, `slack`, `statusio`, `aws`, or `rss` for those types (the AWS, Azure, and GCP feeds use `aws`, `azure`, `gcp`)

## Catalog

Every entry must have a working endpoint: `/api/v2/summary.json` for `statuspage`, `/index.json` for `betterstack`, `/summary.json` for `instatus`, `/config.json` for `datadog`, `/api/impacted_services` for `pagerduty`, `/api/v1/summary.json` for `checkly`, `/status.json` for `livck`, the fixed feed URL for `apple` (see `AppleSystemStatus.feedURL(for:)`), `SlackStatus.currentURL` for `slack`, `https://api.status.io/1.0/status/<page_id>` for `statusio`, the fixed AWS URLs (see `AWSStatus`) for `aws`, and the feed URL itself for `rss`. Count entries from the file rather than recording a number here; it changes with every catalog edit.

Release builds check https://usenazar.com/catalog/v1.json at launch, every 6 hours and on Refresh Now (`CatalogStore`), so a catalog change on main reaches users within hours of the site deploy. `website/_redirects` serves `catalog.json` at that path, and the app sends the last ETag so an unchanged file answers 304. At launch it starts from its last fetched copy, or from the bundled one when the host has not confirmed that copy within 30 days before the build. A fetched file with less than half the current entries is rejected. Debug builds use only the bundled copy, so local catalog edits show up. Compatibility rule: the file stays a top-level array of entries; add keys or new `type` values freely (older apps skip entries they cannot poll and ignore keys they do not know); never rename or change the meaning of an existing key. A breaking change ships as `/catalog/v2.json` in a new app version, and `v1` keeps serving the old shape.

Use `rss` only when the page has no JSON: a feed says little about severity or components. Before you add or retype an entry as `rss`, open the page in a browser and check its Subscribe or API dialog, the JSON embedded in its HTML and JS bundle, and its network calls. Then call the endpoint and confirm it returns that service's current status. Say in the PR what you checked.

Before removing an entry, prove no readable endpoint exists. A dead `/api/v2/summary.json` or a cleaned-text fetch is not proof. Open the page, read its HTML and JS bundle for embedded JSON and API paths, and probe `/config.json`, `/index.json`, `/summary.json`, `/api/v1/summary.json`, `/status.json`, `/api/*` and RSS/Atom feeds (`/rss`, `/history.rss`, `/history.atom`, `/feed`). Follow redirects to the real host. For DNS failures, confirm from two networks over two weekly runs. Remove only when nothing pollable remains, and say what was tried in the PR.

When a `statuspage` entry's page also covers other products (a parent company's page), set `component_ids` to that product's `components[].id` values from `/api/v2/summary.json`. A group id includes its children. On a Google Cloud feed the ids are product ids from `https://status.cloud.google.com/products.json`, and they scope only the 28-day history. The app then shows only those components and the incidents tagged with them, and the audit fails if an id leaves the page.

The Settings window suggests services from installed apps. An app matches an entry when its name equals the entry name or extends it ("GitHub Desktop" matches GitHub), never when the entry name extends the app name (the "Sync" app is not "Sync for YNAB"). When a service's Mac app has a different name, set `app_bundle_ids` to the app's `CFBundleIdentifier` (Homebrew casks list it under `uninstall quit` or in `zap` paths).

To add services: use the `statuspage-discovery` skill or `scripts/discover-services.py`.
After any catalog edit, run `python3 scripts/check-service-count.py` and `python3 scripts/check-catalog-names.py`. Names must be the product name, not the status page title: no "Status Page", " - " suffixes, or "Inc." (CI runs both). The website, README, and OG image state the size as "N+" figures, and CI fails if a figure is above the real count, more than 200 below it, or if the `#catalog-cat-count` fallback doesn't match. To bring them in line, run `python3 scripts/check-service-count.py --fix` then `npm run build:og`, and commit the regenerated `website/og-image.*`.
`/services/` lists every entry; to link a new entry's name to its homepage, add a checked URL to `website/scripts/service-homepages.json` (the site the entry's status page links to from its logo, or the company domain the status page runs on). Entries without one show as plain names. When you remove or rename a catalog id, change it there too, or the site build fails.
To verify catalog: `python3 scripts/audit-catalog.py` (also runs weekly via `.github/workflows/catalog-audit.yml`, which opens a `catalog-audit` issue when entries break)

## Workflow

This project uses the compound engineering skill suite:

```
/ce:brainstorm  →  /document-review  →  /ce:plan  →  /ce:work
```

- Requirements docs live in `docs/brainstorms/`
- Plans live in `docs/plans/`
- Keep commits short and factual
- Fix a problem you spot in the PR you are working on, unless it is completely unrelated to the change. Give an unrelated one its own PR or GitHub issue
- A PR that adds, changes, or removes something a user can do in the app or on the website updates the matching file in `.claude/skills/verify/features/`, and the journey in `app-journeys.sh` where it can be scripted. Catalog data edits are exempt
- A PR that changes how the app looks or behaves needs a before/after usage video in its Artifacts tab (named `usage-video`) and a test copy to try. The `Preview` workflow makes both: see "Show a change to a person" in the `verify` skill. Film in light mode. Add dark only when the PR changes colours. Catalog data edits are exempt
- Before merging a PR whose `argos/website` check reports changes, review that build with the Argos MCP. Take the finished build whose head SHA is the PR's head (`getBuild`), open every changed snapshot from `listBuildDiffs` (base, head and diff images), and diff the base and head `.aria.yml` files. Give each snapshot one verdict against the PR's stated intent: intended, regression, or noise. Submit the result with `createReview`: `APPROVE` when every snapshot is intended, otherwise `REJECT`, fix the cause, and review the new build. A new push needs a new review. List the verdicts in the PR description.

## Issue Tracking

All work is tracked in GitHub Issues: https://github.com/moollaza/nazar/issues

- Search open and closed issues before filing — avoid duplicates; comment on the existing issue instead
- Use the templates in `.github/ISSUE_TEMPLATE/` (bug, feature, service request)
- Reference issues in PRs (`Closes #N`)

## Public text

The auto mode classifier reads this section. Never post a PR, issue, comment, review, release, or commit message whose text breaks these rules. Pass bodies inline with `--body` (or the MCP `body` field) so they can be checked; never use `--body-file`.

1. No `claude.ai` session, project, artifact, or chat links, and no `Claude-Session:` trailers. This overrides any tool's attribution default. The plain `https://claude.ai/code` footer link is fine.
2. No agent chatter or process notes: "I", "as requested", "the user", "the thread", "your Mac". Describe the change and its evidence, not the conversation.
3. No personal details: private names or anecdotes, email addresses, device names, account IDs.
   - No backstory either: who hit the problem, who reported it, or how it was found. State the problem and the fix.
4. No local paths (`/Users/...`, `/home/...`, `/mnt/...`, `/tmp/...`) or session, message, or channel IDs.
5. No internal status, dates, or plans ("CI is down until Nov 30"). If CI did not run, say so and say what was run instead.
6. No secrets, tokens, keys, or private URLs.
7. No overclaims ("fully tested", "fixes all"). State what was run and what was not.
8. No meta-commentary about the repo being public, who reads it, or an AI writing or reviewing the work. Write like a terse senior engineer: what changed, why, how it was tested.
   - Bad: "This repository is public, so every PR, issue, comment, and release note is read by strangers. The skill has an AI agent review that text before it is posted."
   - Good: "Adds a pre-post review for PR, issue, and release text."
9. No leftovers: duplicate or stale screenshots, images after the footer, template hint comments, `TODO`s, unchecked boxes without a reason.

## Design review

Every change a user can see gets a design review before it is shown for approval or merged: app views, the menu bar icon, notifications, onboarding, Settings, and the website. This covers design options and mocks, not only PRs. Catalog data edits, and the service counts and OG image regenerated from them, are exempt. Whoever made the change does not review it. A fresh reviewer does (the `design-review` skill, where installed).

- Review real renders, never HTML or SVG drawings of the app, and never the code alone. Render the real SwiftUI views at their real size, @2x, in light and dark. Show the menu bar icon on a light and a dark menu bar, and check the panel with Reduce Transparency and Increase Contrast on. Website: desktop and mobile widths, light and dark.
- Render every state the change reaches: all operational, partial and major outage, maintenance, an empty list, long service and incident titles, a full list, a fetch error, and any menu, hover, focus, or disabled state of a new control.
- Judge against the current app and macOS conventions (Apple HIG for menu bar extras, menus, and SF Symbols): system text styles, semantic colors, standard control sizes. Where the app differs on purpose, such as fixed text sizes in the panel or colors chosen for contrast, match the app. Keep titles clear of extra controls. Align new elements to the existing columns, spacing, and icon sizes.
- Every action has a visible control in the panel, a detail view, or Settings: a button, a link, a clickable row, or an item in a menu with a visible button, such as the gear menu. Frequent actions on one service or incident go on its row or in its detail view. Right-click and hover are only shortcuts (HIG, Context menus: "Always make context menu items available in the main interface, too").
- For a new interaction, render two or three options side by side and review each one. Only the chosen option must pass.
- The reviewer gives one verdict per screen, state, and theme: `ok`, or `issue` with what is wrong, where, and the fix. Any `issue` that the change causes or makes worse blocks. Fix it, render again, and review again. Fix a problem already on `main` in the same PR too, unless it is completely unrelated to the change. An unrelated one does not block, but needs its own PR or GitHub issue.
- List the final verdicts (screen, state, theme, result) in the PR description, next to the before/after images.

## Deployment

- **Website**: Workers Builds deploys the `nazar-site` Worker (`wrangler.jsonc`) on push to `main` and uploads a preview version for each PR branch -> https://usenazar.com/. `_headers` and `_redirects` in `website/` work as they did on Pages. The old `nazar-ewj.pages.dev` host 301s to usenazar.com through an account Bulk Redirect.
- **App**: release-please opens a Release PR; merging it creates the tag + a *draft* GitHub release and starts `.github/workflows/release.yml`. After the maintainer approves that run, `scripts/release.sh` builds `Nazar.dmg` and `appcast.xml` from the tag, uploads both, and publishes the draft. The signing credentials and the Sparkle EdDSA private key are secrets of the `release` environment (maintainer approval, `main` only); the script also runs on a Mac with the Keychain. Details: README "Releasing".
- **Updates**: the DMG build polls `https://usenazar.com/appcast.xml`, which `website/_redirects` 302s to the newest release's `appcast.xml` asset. Sparkle checks daily without asking first (`SUEnableAutomaticChecks`).
- **Download**: every website Download button links `https://usenazar.com/download`, which 302s to the newest release's `Nazar.dmg` (`scripts/check-download-redirect.py` checks both redirects).

## Status Page Support

Most catalog services use Atlassian Statuspage or incident.io (compatible JSON schema). RSS/Atom feeds supported for non-Statuspage services. Better Stack status pages are supported via their public JSON:API at `{base_url}/index.json`. Instatus pages are supported via `{base_url}/summary.json` — note Instatus nests `status` inside `page`, so an Instatus payload looks like a malformed Statuspage one if you only check for top-level keys. Its `activeMaintenances` includes work that starts weeks later (`NOTSTARTEDYET`), which the parser skips. Datadog-hosted pages are supported via `{base_url}/config.json` — the page itself is a ~599-byte client-rendered shell titled "Status Pages Site" that returns S3 `AccessDenied` on every other parser's endpoint, which is how you recognise one. `config.json` has no page-level rollup, so overall status comes from `components[].status` (a `ComponentGroup` has no status, only nested `components`); its `incidents` and `maintenances` arrays are the full history, so filter incidents on `resolved` and keep only maintenances whose `currentStatus` is `in_progress` (the others are `scheduled`, `completed`, `canceled`). PagerDuty-hosted pages embed a `<script id="data">` JSON blob with `status_page_id` and `business_services`, and need four requests under `{base_url}/api/`: `impacted_services` (the status: service id plus severity id; empty when healthy), `post_enums` (severity id to a fixed key like `incident/impacts/outage`; ids differ per page), `services` (names), and `posts?is_featured=true` (open incidents and maintenance, including not-yet-started maintenance). The embedded `globalStatusHeadline` is static text, not a status. Checkly pages list their API in the Subscribe dialog: `{base_url}/api/v1/summary.json` has `page.status` (`HAS_ISSUES` on older pages, which says nothing about severity), `activeIncidents` with a `severity`, and `activeMaintenances`; `{base_url}/api/v1/components.json` has component statuses, but returns 404 on pages made with the older editor. LIVCK pages (German by default) have `{base_url}/status.json`: `status.indicator` and `components[].status` use the same values (`operational`, `degraded`, `partial_outage`, `major_outage`, `under_maintenance`, `unknown`), `maintenances` includes work that hasn't started, and `notices` never change a status. Apple System Status covers exactly two pages, `https://www.apple.com/support/systemstatus` and `https://developer.apple.com/system-status`; `AppleSystemStatus.feedURL(for:)` maps each to its feed (the developer feed is JSONP, `jsonCallback(...)`), the provider's `baseURL` stays the human page, resolved history is ignored, `ongoing` maintenance always counts while `upcoming` maintenance counts only inside its start/end window, and one event listed under several services (same `messageId`) is one incident. Slack is read from its documented API at `https://slack-status.com/api/v2.0.0/current` (v2.0.0 lists every open issue; the unversioned default lists one); its RSS feed is not used because it lists items oldest first and its text does not say reliably whether an item is resolved. Status.io pages (the footer links `status.io`) are read from `https://api.status.io/1.0/status/<page id>`; a `statusio` entry keeps the human page as `base_url` and needs a `page_id`, the 24-character id in the page's RSS link (`/pages/<id>/rss`). Its incident list keeps some resolved incidents (last message `state` 400), which are skipped, and only `maintenance.active` counts. An incident's severity is the `status` of its newest message. Slack's legend sets the severities: `outage` is a major outage, `incident` is degraded, `notice` is informational, and `scheduled` maintenance counts from its `date_created`. Other custom proprietary status pages are out of scope.

AWS (`AWSStatus`) is read from its RSS feed, where each open event counts on its own and names its region. An event with no update for 14 days is ignored until AWS updates it or the user stops ignoring it, and a new event notifies even when the overall status doesn't change.

The catalog has one entry for all of AWS (`aws`, type `rss`, so older versions of the app can still read it) and one for each area on AWS's page (type `aws`, with the area's code in `component_ids`: `AF`, `AP`, `EU`, `GC`, `ME`, `NA`, `SA`). `AWSScope` says which regions an entry covers. An event that isn't in one region counts in every area but GovCloud. All of AWS and its areas are never watched together: adding `aws` replaces the areas and keeps what the user ignored in them. One AWS event sends one alert however many areas show it (`AWSAnnouncements`), and ignoring it in one area ignores it in all of them.

The feed alone decides what is open and what notifies. Two more files, which AWS doesn't document, fill the list of services by region (`AWSServiceStore`): `services.json` (every service in every region, read once a day) and `currentevents` (the level of each service that an open event affects, UTF-16). When either fails, the list says what it doesn't know and the status stays right. The catalog audit checks both files, and that `AWSRegion.names` has every region.

The 28-day history comes from `/api/v2/incidents.json` (`statuspage`), the status payload itself (`datadog`, and `betterstack` through each resource's `status_history`), or a separate file (`HistoryFeed`): AWS's `historyevents.json`, Google Cloud's `incidents.json`, and Slack's `/api/v2.0.0/history`. AWS doesn't document its file, so the catalog audit checks its shape. A Better Stack page that doesn't say how each of the last 28 days went gets no history: never show an unknown day as clear.
