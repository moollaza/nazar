# Nazar

Nazar watches the services you depend on, right from your macOS menu bar.

[**usenazar.com**](https://usenazar.com/) · [Download](https://usenazar.com/download) · [Request a service](https://github.com/moollaza/nazar/issues/new?template=service_request.yml)

<img src="docs/assets/screenshot.png" alt="The Nazar menu bar panel listing watched services and their status" width="420">

## Features

- Monitor 1,800+ services from your menu bar
- Outage alerts and service updates for tools you rely on
- Built-in catalog with one-click setup (5 services in under 60 seconds)
- Color-coded menu bar icon (green/yellow/orange/red)
- Supports Atlassian Statuspage, incident.io, Better Stack, Instatus, Datadog, PagerDuty, Apple System Status, and Slack status pages, plus RSS/Atom feeds
- Configurable per-service poll intervals
- Native macOS app (SwiftUI, no Electron)
- Free and open source ([Apache-2.0](LICENSE))

## Install

[Download the latest `Nazar.dmg`](https://usenazar.com/download), open it, and drag Nazar to Applications. Earlier versions are on [GitHub Releases](https://github.com/moollaza/nazar/releases).

Requires macOS 14 (Sonoma) or later.

> [!NOTE]
> Nazar keeps itself up to date, but 1.3.0 and earlier shipped without the updater. If you're on one of those, [download the latest `.dmg`](https://usenazar.com/download) once and replace the app. Updates are automatic after that.

## Development Setup

**Prerequisites:** Xcode 15+, macOS 14+

```bash
git clone https://github.com/moollaza/nazar.git
cd nazar
open StatusMonitor.xcodeproj
```

Build and run the `StatusMonitor` scheme in Xcode.

The internal Xcode project, target, and scheme still use `StatusMonitor` for build continuity. The shipped app name is Nazar.

**CLI build:**

```bash
xcodebuild -project StatusMonitor.xcodeproj -scheme StatusMonitor -configuration Release build
```

## Releasing

One-time setup:

**1.** (Optional but recommended) Install `create-dmg` for a polished install-DMG layout with the app icon + "drag to Applications" arrow:

```bash
brew install create-dmg
```

The release script works without it — falls back to a plain DMG + symlink. Drag-to-install still works, just no background image.

**2.** Store your Apple notarization credentials in the macOS Keychain:

```bash
xcrun notarytool store-credentials AC_PASSWORD \
    --apple-id <your-apple-id-email> \
    --team-id W4HBM3A7DC \
    --password <app-specific-password>
```

Generate the app-specific password at [appleid.apple.com](https://appleid.apple.com) → Sign-In and Security → App-Specific Passwords. The credentials live in your Keychain; `AC_PASSWORD` is just the default profile name the release script references. Set `KEYCHAIN_PROFILE=<profile>` when running the script to use a different profile name.

**3.** Generate the Sparkle signing key (once, ever). Sparkle verifies every update against the public half, which is committed in `Config/Sparkle.xcconfig`; the private half signs the appcast and must never leave your Keychain.

```bash
# Resolve Sparkle first (open the project in Xcode once, or run any xcodebuild
# with -clonedSourcePackagesDirPath build/release/SourcePackages).
BIN=build/release/SourcePackages/artifacts/sparkle/Sparkle/bin
"$BIN/generate_keys"                      # creates the pair, prints the public key
"$BIN/generate_keys" -x /tmp/sparkle.key  # export the private half
secret put sparkle-ed-private-key < /tmp/sparkle.key
rm -P /tmp/sparkle.key
```

Put the printed public key in `Config/Sparkle.xcconfig` as `SPARKLE_PUBLIC_EDKEY`, and keep an offline backup of the exported private key. Losing it isn't fatal — a Developer ID-signed app can ship a new public key in an update signed with the same certificate — but recovery depends on that certificate surviving, so back it up anyway.

Merging the release-please PR creates the tag and a **draft** GitHub release. From the tag, build and publish it:

```bash
git fetch --tags && git checkout vX.Y.Z
scripts/release.sh
```

The script builds a signed, notarized, stapled `build/release/Nazar.dmg` and a signed `build/release/appcast.xml`, uploads both to the draft, and publishes it. It then downloads both from usenazar.com and fails unless they match the files it built. The release is never public without its DMG and appcast. The script refuses a release that is already published.

`https://usenazar.com/download` and `https://usenazar.com/appcast.xml` redirect to the newest release's `Nazar.dmg` and `appcast.xml` assets (`website/_redirects`). Installed copies poll the appcast; the website's Download buttons use `/download`.

For a local smoke test without hitting Apple's notary service:

```bash
scripts/release.sh --skip-notarize
```

Versioning: `Config/Version.xcconfig` is the only place the app version lives. release-please bumps its `MARKETING_VERSION` in the Release PR, so the tag and `CFBundleShortVersionString` always match. `release.sh` fails if they don't, and sets `CFBundleVersion` to `git rev-list --count HEAD` (never lower than the xcconfig's `CURRENT_PROJECT_VERSION`) so every release gets a higher build number. Run it from a full clone of the tag commit.

release-please creates the tag and GitHub release with the `RELEASE_PLEASE_TOKEN` secret: a fine-grained PAT scoped to this repo with Contents, Pull requests, Issues and Workflows set to read/write. GitHub refuses to create a release whose tag range changes `.github/workflows/` unless the token has the Workflows permission, which `GITHUB_TOKEN` never has. To run release-please locally instead, first add the scope with `gh auth refresh -h github.com -s workflow`.

## Tech Stack

- Swift 5.9+, SwiftUI
- `@Observable` (Swift 5.9 macro)
- `URLSession` for network polling
- App Sandbox with `com.apple.security.network.client`
- `LSUIElement` menu bar accessory (no Dock icon)
- Static website in `website/`, deployed as a Cloudflare Worker with static assets by Workers Builds (`wrangler.jsonc`)
- `website/catalog.json` is committed and served as is; `npm run build:site` copies `website/` to `dist/` and adds the compiled CSS, the prerendered catalog page and `/services/`; website visual CI verifies it matches `Resources/catalog.json`. The app also fetches it as https://usenazar.com/catalog/v1.json (a rewrite in `website/_redirects`) and falls back to the bundled copy

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md) for guidelines. To request a missing service, use the [Service Request issue template](https://github.com/moollaza/nazar/issues/new?template=service_request.yml).

## License

[Apache License 2.0](LICENSE).
