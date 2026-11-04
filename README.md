# Nazar

Nazar watches the services you depend on, right from your macOS menu bar.

[**usenazar.com**](https://usenazar.com/) · [Download](https://github.com/moollaza/nazar/releases) · [Request a service](https://github.com/moollaza/nazar/issues/new?template=service_request.yml)

<img src="docs/assets/screenshot.png" alt="The Nazar menu bar panel listing watched services and their status" width="420">

## Features

- Monitor 1,800+ services from your menu bar
- Outage alerts and service updates for tools you rely on
- Built-in catalog with one-click setup (5 services in under 60 seconds)
- Color-coded menu bar icon (green/yellow/orange/red)
- Supports Atlassian Statuspage, incident.io, Better Stack status pages, Apple System Status, and RSS/Atom feeds
- Configurable per-service poll intervals
- Native macOS app (SwiftUI, no Electron)
- Free and open source ([Apache-2.0](LICENSE))

## Install

Download the latest `.dmg` from [GitHub Releases](https://github.com/moollaza/nazar/releases).

Requires macOS 14 (Sonoma) or later.

> [!NOTE]
> Nazar keeps itself up to date, but 1.3.0 and earlier shipped without the updater. If you're on one of those, download the latest `.dmg` once and replace the app. Updates are automatic after that.

## Apple custom services

In Settings, open Services and choose **Add Custom**. Select the `apple` type and add either page URL:

- Apple Developer: `https://developer.apple.com/system-status/`
- Apple System Status: `https://www.apple.com/support/systemstatus/`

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

Build a signed, notarized, stapled DMG:

```bash
scripts/release.sh
```

Output: `build/release/Nazar-<version>.dmg` and `build/release/appcast.xml`.

Upload **both** to the release. The DMG without the appcast is invisible to the updater; the appcast without the DMG points at a 404:

```bash
gh release upload vX.Y.Z \
    build/release/Nazar-X.Y.Z.dmg \
    build/release/appcast.xml --repo moollaza/nazar
```

Installed copies fetch `https://usenazar.com/appcast.xml`, which redirects to the newest release's `appcast.xml` asset (`website/_redirects`).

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
- Static website in `website/`, deployed by Cloudflare Pages Git integration
- `website/catalog.json` is committed for no-build Pages deploys; website visual CI verifies it matches `Resources/catalog.json`

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md) for guidelines. To request a missing service, use the [Service Request issue template](https://github.com/moollaza/nazar/issues/new?template=service_request.yml).

## License

[Apache License 2.0](LICENSE).
