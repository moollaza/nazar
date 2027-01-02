# Nazar

Nazar watches the services you depend on, right from your macOS menu bar.

[**usenazar.com**](https://usenazar.com/) · [Download](https://usenazar.com/download) · [Request a service](https://github.com/moollaza/nazar/issues/new?template=service_request.yml)

<img src="docs/assets/screenshot.png" alt="The Nazar menu bar panel listing watched services and their status" width="420">

## Features

- Monitor 1,800+ services from your menu bar
- Outage alerts and service updates for tools you rely on
- Built-in catalog with one-click setup (5 services in under 60 seconds)
- Color-coded menu bar icon (green/yellow/orange/red)
- Supports Atlassian Statuspage, incident.io, Better Stack, Instatus, Datadog, PagerDuty, Checkly, LIVCK, Status.io, Apple System Status, and Slack status pages, plus RSS/Atom feeds
- Configurable per-service poll intervals
- Native macOS app (SwiftUI, no Electron)
- Free and open source ([Apache-2.0](LICENSE))

## Install

[Download the latest `Nazar.dmg`](https://usenazar.com/download), open it, and drag Nazar to Applications. Earlier versions are on [GitHub Releases](https://github.com/moollaza/nazar/releases).

Requires macOS 14 (Sonoma) or later.

> [!NOTE]
> Nazar keeps itself up to date, but 1.3.0 and earlier shipped without the updater. If you're on one of those, [download the latest `.dmg`](https://usenazar.com/download) once and replace the app. Updates are automatic after that.

## Development Setup

**Prerequisites:** Xcode 26+ on macOS 26+ (the app icon is an Icon Composer file). The app itself runs on macOS 14+.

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

Before the first release, [set up the `release` environment](#set-up-the-release-environment).

1. Merge the release-please PR. This creates the tag and a **draft** GitHub release, and starts a "Release" run.
2. Approve the run, named `Release vX.Y.Z`, in the repository's Actions tab. Reject any older run that still waits. `release.sh` doesn't publish a version older than the latest release.

The run executes `scripts/release.sh` from the tag. The script builds a signed, notarized, stapled `Nazar.dmg` and a signed `appcast.xml`, uploads both to the draft, and publishes it. It then downloads both from GitHub's latest-release links and fails unless they match the files it built. The release is never public without its DMG and appcast. The script refuses a release that is already published.

`https://usenazar.com/download` and `https://usenazar.com/appcast.xml` redirect to the newest release's `Nazar.dmg` and `appcast.xml` assets (`website/_redirects`). Installed copies poll the appcast; the website's Download buttons use `/download`.

### Set up the `release` environment

Do this once, before anything runs the Release workflow. GitHub creates a missing environment with no protection.

Create the environment. Only the maintainer can approve a run, and only `main` can use the secrets. The last command stops release tags from being moved or deleted.

```bash
gh api -X PUT repos/moollaza/nazar/environments/release \
    -F 'reviewers[][type]=User' -F "reviewers[][id]=$(gh api user --jq .id)" \
    -F 'deployment_branch_policy[protected_branches]=false' \
    -F 'deployment_branch_policy[custom_branch_policies]=true'
gh api repos/moollaza/nazar/environments/release/deployment-branch-policies -f name=main
gh api repos/moollaza/nazar/rulesets --input - <<'JSON'
{"name": "release tags", "target": "tag", "enforcement": "active",
 "conditions": {"ref_name": {"include": ["refs/tags/v*"], "exclude": []}},
 "rules": [{"type": "update"}, {"type": "deletion"}]}
JSON
```

Leave "Prevent self-review" off, or the maintainer can't approve a run they started. A token with the `repo` scope or Deployments write access can also approve a run, and one with Administration write access can remove these protections. Give none of them to automation.

Then add six secrets:

| Secret | Value |
| --- | --- |
| `DEVELOPER_ID_P12` | A "Developer ID Application" certificate from the G2 Sub-CA with its private key, exported from Keychain Access as `.p12`, in base64. It is valid for one year. |
| `DEVELOPER_ID_P12_PASSWORD` | The password of that `.p12` |
| `NOTARY_KEY` | The `.p8` file of an App Store Connect team API key with the Developer role |
| `NOTARY_KEY_ID` | The key ID of that API key |
| `NOTARY_ISSUER_ID` | The issuer ID shown above the team keys in App Store Connect |
| `SPARKLE_ED_PRIVATE_KEY` | The Sparkle EdDSA private key |

Each command reads the value from a file or a pipe. For the three `pbpaste` commands, copy the value first.

```bash
base64 -i developer-id.p12 | gh secret set DEVELOPER_ID_P12 --env release --repo moollaza/nazar
pbpaste | gh secret set DEVELOPER_ID_P12_PASSWORD --env release --repo moollaza/nazar
gh secret set NOTARY_KEY --env release --repo moollaza/nazar < AuthKey_XXXXXXXXXX.p8
pbpaste | gh secret set NOTARY_KEY_ID --env release --repo moollaza/nazar
pbpaste | gh secret set NOTARY_ISSUER_ID --env release --repo moollaza/nazar
secret get sparkle-ed-private-key | gh secret set SPARKLE_ED_PRIVATE_KEY --env release --repo moollaza/nazar
```

Delete `developer-id.p12` and the `.p8` file afterwards, or move them to your offline backup.

### Dry run

A run with no tag builds `main`, signs, notarizes and makes the signed appcast, and uploads nothing. It needs the same approval. Do one after you add or renew a secret.

```bash
gh workflow run release.yml --repo moollaza/nazar --ref main
```

### If a run fails or doesn't start

If the release is still a draft, choose "Re-run failed jobs", or start a new run with the tag. A new run replaces files that are already on the draft.

```bash
gh workflow run release.yml --repo moollaza/nazar --ref main -f tag=vX.Y.Z
```

If the release is already published, don't run it again. To replace its files, build them on a Mac from the tag and upload both together, because the appcast's signature covers that exact DMG:

```bash
git fetch --tags && git checkout vX.Y.Z
scripts/release.sh --dry-run
gh release upload vX.Y.Z build/release/Nazar.dmg build/release/appcast.xml --repo moollaza/nazar --clobber
```

### Release from a Mac

This is the fallback. Reject or cancel the "Release" run first, so that only one of the two publishes.

One-time setup:

**1.** Install `create-dmg`, which lays out the DMG window (`scripts/dmg/`):

```bash
brew install create-dmg
```

**2.** Store your Apple notarization credentials in the macOS Keychain:

```bash
xcrun notarytool store-credentials AC_PASSWORD \
    --apple-id <your-apple-id-email> \
    --team-id W4HBM3A7DC \
    --password <app-specific-password>
```

Generate the app-specific password at [appleid.apple.com](https://appleid.apple.com) → Sign-In and Security → App-Specific Passwords. The credentials live in your Keychain; `AC_PASSWORD` is just the default profile name the release script references. Set `KEYCHAIN_PROFILE=<profile>` when running the script to use a different profile name.

**3.** Generate the Sparkle signing key (once, ever). Sparkle verifies every update against the public half, which is committed in `Config/Sparkle.xcconfig`; the private half signs the appcast and belongs only in your Keychain and the `release` environment.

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

Then build and publish from the tag:

```bash
git fetch --tags && git checkout vX.Y.Z
scripts/release.sh
```

The files are in `build/release/`. `scripts/release.sh --dry-run` does everything except upload and publish. For a local smoke test without Apple's notary service:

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
- `npm run build:site` copies `website/` and `Resources/catalog.json` to `dist/` and adds the compiled CSS, the prerendered catalog page and `/services/`. The app also fetches the catalog as https://usenazar.com/catalog/v1.json (a rewrite in `website/_redirects`) and falls back to the bundled copy

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md) for guidelines. To request a missing service, use the [Service Request issue template](https://github.com/moollaza/nazar/issues/new?template=service_request.yml).

## License

[Apache License 2.0](LICENSE).
