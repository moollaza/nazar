#!/usr/bin/env python3
"""Generate the crawlable service pages from Resources/catalog.json.

Writes website/services/<id>.html for each FEATURED id, website/services/index.html,
and website/sitemap.xml. With --check, builds in memory and fails if the files on
disk are stale, missing, or orphaned, or if the app strings the pages quote have
changed in the Swift source.
"""
import argparse
import html
import json
import sys
from pathlib import Path
from string import Template
from urllib.parse import urlparse

ROOT = Path(__file__).resolve().parent.parent
CATALOG = ROOT / "Resources" / "catalog.json"
SITE = ROOT / "website"
SERVICES = SITE / "services"
ORIGIN = "https://usenazar.com"
DOWNLOAD = "https://github.com/moollaza/nazar/releases/latest"
GITHUB = "https://github.com/moollaza/nazar"
REQUEST = "https://github.com/moollaza/nazar/issues/new?template=service_request.yml"
FATHOM = '<script src="https://cdn.usefathom.com/script.js" data-site="BEFUXWLN" data-included-domains="usenazar.com,www.usenazar.com" defer></script>'
HINT = "run: python3 scripts/build-service-pages.py"
RELATED = 6

FEATURED = (
    "asana",
    "github",
    "notion",
    "figma",
    "linear",
    "zoom",
    "jira",
    "confluence",
    "trello",
    "dropbox",
    "box",
    "openai",
    "anthropic",
    "cursor",
    "hugging-face",
    "vercel",
    "netlify",
    "cloudflare",
    "digitalocean",
    "render",
    "flyio",
    "aws",
    "azure",
    "gcp",
    "supabase",
    "mongodb",
    "stripe",
    "plaid",
    "shopify",
    "twilio",
    "sendgrid",
    "discord",
    "intercom",
    "hubspot",
    "datadog",
    "sentry",
    "bitbucket",
    "npm",
    "postman",
    "airtable",
    "miro",
    "canva",
    "loom",
    "calendly",
    "webflow",
    "monday",
    "clickup",
    "1password",
    "zapier",
)

STATIC = ["/", "/privacy"]
DIRECTORY = "/services/"
SITEMAP_META = {"/": ("monthly", "1.0"), "/privacy": ("yearly", "0.3"), DIRECTORY: ("monthly", "0.8")}
SERVICE_META = ("monthly", "0.6")

# Strings the pages quote from the app: (source file, exact substring, template line to update).
APP_STRINGS = (
    ("Views/DashboardView.swift", '"Filter or add a service…"', 'step 2 in render_service ("Filter or add a service…")'),
    ("Views/DashboardView.swift", 'Label("Add"', 'step 3 in render_service ("Click Add")'),
    ("Models/Models.swift", "pollIntervalSeconds: Int = 60", 'step 3 in render_service ("every minute")'),
    ("Models/Models.swift", '"Partial Outage"', 'the notification mock in render_service ("Partial Outage")'),
    ("Services/NotificationService.swift", r'"\(provider): \(to.label)"', "the notification mock title in render_service"),
    ("Services/NotificationService.swift", r'"\(from.label) → \(to.label)"', "the notification mock body in render_service"),
)

PAGE = Template("""<!doctype html>
<html lang="en">
  <head>
    <meta charset="UTF-8" />
    <meta name="viewport" content="width=device-width, initial-scale=1.0" />
    <meta name="color-scheme" content="light dark" />
    <meta name="theme-color" content="#ffffff" media="(prefers-color-scheme: light)" />
    <meta name="theme-color" content="#0a0a0f" media="(prefers-color-scheme: dark)" />

    <title>$title</title>
    <meta name="description" content="$description" />
    <link rel="canonical" href="$canonical" />

    <script>
      (function () {
        try {
          const saved = localStorage.getItem('theme') || 'auto';
          if (saved === 'light') document.documentElement.style.colorScheme = 'light';
          else if (saved === 'dark') document.documentElement.style.colorScheme = 'dark';
        } catch {}
      })();
    </script>

    <link rel="icon" type="image/svg+xml" href="/favicon.svg" />
    <link rel="icon" type="image/png" sizes="32x32" href="/favicon-32.png" />
    <link rel="apple-touch-icon" sizes="180x180" href="/apple-touch-icon.png" />
    <link rel="stylesheet" href="/page.css" />
  </head>
  <body>
    <header class="site-header">
      <div class="$wrap">
        <a href="/" class="brand">Nazar</a>
      </div>
    </header>

$body
    <footer class="site-footer">
      <div class="$wrap">
        <a href="/">&larr; Back to Nazar</a>
        <a href="$directory">All services</a>
        <a href="$github" rel="noopener noreferrer">GitHub</a>
      </div>
    </footer>

    $fathom
  </body>
</html>
""")


def page(path: str, title: str, description: str, body: str, wide: bool = False) -> str:
    return PAGE.substitute(
        title=title,
        description=description,
        canonical=ORIGIN + path,
        wrap="wrap wrap-wide" if wide else "wrap",
        body=body,
        directory=DIRECTORY,
        github=GITHUB,
        fathom=FATHOM,
    )


def figure(count: int) -> str:
    return f"{count // 100 * 100:,}+"


def host(url: str) -> str:
    return urlparse(url).netloc


def source_label(entry: dict, official: bool = False) -> str:
    kind = "status feed" if entry["type"] == "rss" else "status page"
    return f"official {kind}" if official else kind


def service_path(entry_id: str) -> str:
    return f"/services/{entry_id}"


def related_for(entry: dict, by_id: dict[str, dict]) -> list[dict]:
    pool = [by_id[fid] for fid in FEATURED if fid != entry["id"]]
    pool.sort(key=lambda e: e["category"] != entry["category"])
    return pool[:RELATED]


def render_service(entry: dict, related: list[dict], count: int) -> str:
    e = html.escape
    name = e(entry["name"])
    kind = source_label(entry)
    related_links = "\n".join(f'        <li><a href="{service_path(e(r["id"]))}">{e(r["name"])}</a></li>' for r in related)
    body = f"""    <main id="main" class="wrap">
      <h1>{name} outage alerts on your Mac</h1>
      <p class="lead">
        Nazar is a free, open-source menu bar app for macOS. {name} is in its built-in catalog, so there is nothing to
        set up. When {name} reports an outage on its {kind}, or recovers, Nazar shows a Mac notification and
        changes its menu bar icon.
      </p>
      <a class="button" href="{DOWNLOAD}" rel="noopener noreferrer">Download Nazar</a>

      <dl class="facts">
        <dt>Status source</dt>
        <dd><a href="{e(entry["base_url"])}" rel="noopener noreferrer">{e(host(entry["base_url"]))}</a> ({source_label(entry, official=True)})</dd>
        <dt>Category</dt>
        <dd>{e(entry["category"])}</dd>
        <dt>Price</dt>
        <dd>Free and open source (Apache-2.0)</dd>
        <dt>Requirements</dt>
        <dd>macOS 14 or later. No account.</dd>
      </dl>

      <h2>Add {name} in three steps</h2>
      <ol>
        <li><a href="{DOWNLOAD}" rel="noopener noreferrer">Download Nazar</a> and open it.</li>
        <li>Click the Nazar icon in the menu bar and type &ldquo;{name}&rdquo; in the &ldquo;Filter or add a service&hellip;&rdquo; field.</li>
        <li>Click Add. Nazar checks {name}'s status every minute.</li>
      </ol>

      <h2>What the alert looks like</h2>
      <div class="notification" role="img" aria-label="Example notification: {name}: Partial Outage">
        <strong>{name}: Partial Outage</strong>
        <span>Operational &rarr; Partial Outage</span>
      </div>
      <p>You get another notification when {name} is back to Operational.</p>

      <h2>Good to know</h2>
      <ul>
        <li>Nazar reads {name}'s public {kind}. It alerts when {name} reports a problem there, so it cannot warn you before {name} does.</li>
        <li>Nazar runs on your Mac. It has no account and sends no data about you.</li>
      </ul>

      <h2>Other services you can watch</h2>
      <ul class="related">
{related_links}
      </ul>
      <p><a href="{DIRECTORY}">See all {figure(count)} services</a></p>
    </main>
"""
    return page(
        service_path(entry["id"]),
        f"{name} outage alerts on your Mac · Nazar",
        f"Get a Mac notification when {name} reports an outage. {name} is built into Nazar, a free, open-source menu bar app for macOS 14 or later.",
        body,
    )


def render_directory(entries: list[dict]) -> str:
    e = html.escape
    fig = figure(len(entries))
    by_cat: dict[str, list[dict]] = {}
    for entry in entries:
        by_cat.setdefault(entry["category"], []).append(entry)
    sections = []
    for cat in sorted(by_cat):
        items = []
        for entry in sorted(by_cat[cat], key=lambda x: x["name"].lower()):
            name = e(entry["name"])
            label = f'<a href="{service_path(e(entry["id"]))}">{name}</a>' if entry["id"] in FEATURED else name
            items.append(
                f'          <li>{label} <a class="src" href="{e(entry["base_url"])}" rel="noopener noreferrer">{source_label(entry)}</a></li>'
            )
        sections.append(
            f"        <section>\n          <h2>{e(cat)}</h2>\n          <ul>\n" + "\n".join(items) + "\n          </ul>\n        </section>"
        )
    body = f"""    <main id="main" class="wrap wrap-wide">
      <h1>Services Nazar watches</h1>
      <p class="lead">Nazar watches the official status pages of these {fig} services. Add any of them in one click from the menu bar.</p>
      <a class="button" href="{DOWNLOAD}" rel="noopener noreferrer">Download Nazar</a>
      <p>Missing one? <a href="{REQUEST}" rel="noopener noreferrer">Request it on GitHub</a></p>

      <div class="categories">
{chr(10).join(sections)}
      </div>
    </main>
"""
    return page(
        DIRECTORY,
        "Services Nazar watches · Nazar",
        f"The {fig} services Nazar watches for outages, grouped by category. Nazar is a free, open-source menu bar app for macOS 14 or later.",
        body,
        wide=True,
    )


def render_sitemap(paths: list[str]) -> str:
    out = '<?xml version="1.0" encoding="UTF-8"?>\n<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">\n'
    for path in paths:
        freq, prio = SITEMAP_META.get(path, SERVICE_META)
        out += f"  <url>\n    <loc>{ORIGIN}{path}</loc>\n    <changefreq>{freq}</changefreq>\n    <priority>{prio}</priority>\n  </url>\n"
    return out + "</urlset>\n"


def file_for(path: str) -> Path:
    return SERVICES / ("index.html" if path == DIRECTORY else f"{path.removeprefix('/services/')}.html")


def outputs() -> dict[Path, str]:
    entries = json.loads(CATALOG.read_text())
    by_id = {entry["id"]: entry for entry in entries}
    missing = [f for f in FEATURED if f not in by_id]
    if missing:
        print(f"::error::FEATURED ids not in the catalog: {', '.join(missing)}")
        raise SystemExit(1)
    pages = {service_path(fid): render_service(by_id[fid], related_for(by_id[fid], by_id), len(entries)) for fid in FEATURED}
    pages[DIRECTORY] = render_directory(entries)
    out = {file_for(path): text for path, text in pages.items()}
    out[SITE / "sitemap.xml"] = render_sitemap([*STATIC, DIRECTORY, *(service_path(fid) for fid in FEATURED)])
    return out


def stale_app_strings() -> list[str]:
    problems = []
    for rel, needle, line in APP_STRINGS:
        if needle not in (ROOT / rel).read_text():
            problems.append(f"{rel} no longer contains {needle}; update {line} in scripts/build-service-pages.py")
    return problems


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--check", action="store_true", help="fail if the files on disk differ from a fresh build")
    args = parser.parse_args()

    built = outputs()
    orphans = [p for p in sorted(SERVICES.glob("*.html")) if p not in built] if SERVICES.exists() else []

    if args.check:
        problems = stale_app_strings()
        for path, text in built.items():
            rel = path.relative_to(ROOT)
            if not path.exists():
                problems.append(f"missing: {rel}")
            elif path.read_text() != text:
                problems.append(f"stale: {rel}")
        problems += [f"orphaned: {p.relative_to(ROOT)}" for p in orphans]
        for problem in problems:
            print(f"::error::{problem}")
        if problems:
            print(f"To fix, {HINT}")
            return 1
        return 0

    SERVICES.mkdir(parents=True, exist_ok=True)
    for path in orphans:
        path.unlink()
    for path, text in built.items():
        path.write_text(text)
    return 0


if __name__ == "__main__":
    sys.exit(main())
