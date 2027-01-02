#!/usr/bin/env python3
"""Discover and verify status pages for candidate services.

Given a list of candidate services (name + domain), tries common status page URL
patterns, verifies JSON API works, detects platform, and outputs catalog entries.

Run: python3 scripts/discover-services.py
     python3 scripts/discover-services.py --candidates candidates.json
     python3 scripts/discover-services.py --url "https://status.example.com" --name "Example"

Exit code: 0 if any discovered, 1 if none.
"""

import json
import sys
import urllib.request
import urllib.error
import ssl
import argparse
import time

import pathlib

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import nazar_ua  # noqa: E402 — needs the sys.path line above

URL_PATTERNS = [
    "https://status.{domain}",
    "https://{slug}status.com",
    "https://www.{slug}status.com",
    "https://status.{domain}.com",
    "https://status.{domain}.io",
    "https://{slug}.statuspage.io",
    "https://{slug}.status.atlassian.com",
    "https://{slug}.betteruptime.com",
]

# One identity across the repo's tooling — see scripts/nazar_ua.py. Discovery
# asks the way the app asks, so a page it "discovers" is a page the app can
# actually poll. A browser-impersonation retry used to live here; it found
# nothing the honest UA missed (76/76 identical across a catalog sample) and
# could only ever surface pages the app would then fail on.
HEADERS = nazar_ua.HEADERS


def fetch_json(url, ctx):
    """GET a URL and parse JSON, using the app's User-Agent."""
    try:
        req = urllib.request.Request(url, headers=HEADERS)
        resp = urllib.request.urlopen(req, timeout=15, context=ctx)
        return json.loads(resp.read())
    except Exception:
        return None


def try_url(url, ctx):
    """Probe a status page base URL for a supported machine-readable API.

    Probes, in order:
      1. {url}/api/v2/summary.json — Atlassian Statuspage (and incident.io variants)
      2. {url}/index.json — Better Stack JSON:API. Note: some Atlassian pages
         also mirror Statuspage-schema JSON at /index.json (e.g. NetSuite,
         SAP for Me), so both shapes are fingerprinted here.
      3. {url}/summary.json — Instatus
      4. {url}/api/v1/summary.json — Checkly
      5. {url}/status.json — LIVCK. StatusCast pages answer there too, with another shape

    Returns (json_data, platform, type) or (None, None, None).
    """
    j = fetch_json(url.rstrip("/") + "/api/v2/summary.json", ctx)
    if isinstance(j, dict) and "page" in j and "status" in j:
        has_incidents = bool(j.get("incidents"))
        has_scheduled = bool(j.get("scheduled_maintenances"))
        platform = "atlassian" if (has_incidents or has_scheduled) else "incident.io"
        return j, platform, "statuspage"

    j = fetch_json(url.rstrip("/") + "/index.json", ctx)
    if isinstance(j, dict):
        data = j.get("data")
        if isinstance(data, dict) and "aggregate_state" in data.get("attributes", {}):
            return j, "betterstack", "betterstack"
        if "page" in j and "status" in j:
            # Statuspage-schema JSON served at a non-standard path
            has_incidents = bool(j.get("incidents"))
            has_scheduled = bool(j.get("scheduled_maintenances"))
            platform = "atlassian" if (has_incidents or has_scheduled) else "incident.io"
            return j, platform, "statuspage"

    for path, ptype in (("/summary.json", "instatus"), ("/api/v1/summary.json", "checkly")):
        j = fetch_json(url.rstrip("/") + path, ctx)
        page = j.get("page") if isinstance(j, dict) else None
        if isinstance(page, dict) and isinstance(page.get("status"), str):
            return j, ptype, ptype

    j = fetch_json(url.rstrip("/") + "/status.json", ctx)
    if isinstance(j, dict) and isinstance(j.get("status"), dict) and "notices" in j and isinstance(j.get("components"), list):
        return j, "livck", "livck"

    return None, None, None


def discover_service(name, domain=None, slug=None, ctx=None):
    """Try to find a working status page for a service."""
    if domain is None:
        domain = name.lower().replace(" ", "").replace(".", "")
    if slug is None:
        slug = domain

    # Generate candidate URLs
    candidates = []
    for pattern in URL_PATTERNS:
        try:
            url = pattern.format(domain=domain, slug=slug)
            candidates.append(url)
        except KeyError:
            continue

    for url in candidates:
        j, platform, ptype = try_url(url, ctx)
        if j is not None:
            if ptype == "betterstack":
                page_name = j.get("data", {}).get("attributes", {}).get("company_name") or name
                indicator = j.get("data", {}).get("attributes", {}).get("aggregate_state", "?")
                component_count = sum(
                    1 for item in j.get("included", [])
                    if item.get("type") == "status_page_resource"
                )
            else:
                page_name = j.get("page", {}).get("name", name)
                indicator = j.get("status", {}).get("indicator", "?")
                component_count = len(j.get("components", []))
            return {
                "url": url,
                "platform": platform,
                "type": ptype,
                "page_name": page_name,
                "indicator": indicator,
                "component_count": component_count,
            }

    return None


def verify_url(url, ctx):
    """Verify a specific URL works as a status page."""
    j, platform, ptype = try_url(url, ctx)
    if j is not None:
        if ptype == "betterstack":
            page_name = j.get("data", {}).get("attributes", {}).get("company_name", "")
            indicator = j.get("data", {}).get("attributes", {}).get("aggregate_state", "?")
            component_count = sum(
                1 for item in j.get("included", [])
                if item.get("type") == "status_page_resource"
            )
        else:
            page_name = j.get("page", {}).get("name", "")
            indicator = j.get("status", {}).get("indicator", "?")
            component_count = len(j.get("components", []))
        return {
            "url": url,
            "platform": platform,
            "type": ptype,
            "page_name": page_name,
            "indicator": indicator,
            "component_count": component_count,
        }
    return None


def make_catalog_entry(name, result, category="Uncategorized"):
    """Create a catalog.json entry from discovery result."""
    slug = name.lower().replace(" ", "-").replace(".", "-").replace("/", "-")
    # Clean up consecutive hyphens
    while "--" in slug:
        slug = slug.replace("--", "-")
    slug = slug.strip("-")

    return {
        "id": slug,
        "name": name,
        "base_url": result["url"],
        "type": result.get("type", "statuspage"),
        "category": category,
        "platform": result["platform"],
    }


def main():
    parser = argparse.ArgumentParser(description="Discover and verify status pages")
    parser.add_argument("--candidates", help="JSON file with candidate services")
    parser.add_argument("--url", help="Verify a specific status page URL")
    parser.add_argument("--name", help="Service name (used with --url)")
    parser.add_argument("--output", help="Output file for discovered entries (JSON)")
    parser.add_argument("--delay", type=float, default=0.5, help="Delay between requests (seconds)")
    args = parser.parse_args()

    ctx = ssl.create_default_context()
    discovered = []
    failed = []

    if args.url:
        # Single URL verification mode
        name = args.name or "Unknown"
        print(f"Verifying: {args.url}")
        result = verify_url(args.url, ctx)
        if result:
            entry = make_catalog_entry(name, result)
            print(f"OK    {name:30s}  platform={result['platform']}  indicator={result['indicator']}  components={result['component_count']}")
            print(f"\nCatalog entry:")
            print(json.dumps(entry, indent=2))
            discovered.append(entry)
        else:
            print(f"FAIL  {name:30s}  No valid status page at {args.url}")
            failed.append(name)

    elif args.candidates:
        # Batch discovery from candidates file
        # Format: [{"name": "Service", "domain": "service.com", "category": "Cat"}, ...]
        with open(args.candidates) as f:
            candidates = json.load(f)

        print(f"Discovering status pages for {len(candidates)} candidates...\n")

        for i, cand in enumerate(candidates):
            name = cand["name"]
            domain = cand.get("domain")
            slug = cand.get("slug")
            category = cand.get("category", "Uncategorized")

            # Also try direct URL if provided
            if "url" in cand:
                result = verify_url(cand["url"], ctx)
            else:
                result = discover_service(name, domain=domain, slug=slug, ctx=ctx)

            if result:
                entry = make_catalog_entry(name, result, category)
                discovered.append(entry)
                print(f"OK    {name:30s}  {result['url']:50s}  {result['platform']:12s}  indicator={result['indicator']}  components={result['component_count']}")
            else:
                failed.append(name)
                print(f"FAIL  {name:30s}  No status page found")

            if i < len(candidates) - 1:
                time.sleep(args.delay)

    else:
        # Default: discover from built-in candidate list
        print("No candidates provided. Use --candidates FILE or --url URL")
        print("\nExample candidates.json:")
        print(json.dumps([
            {"name": "Stripe", "domain": "stripe.com", "category": "Payments"},
            {"name": "AWS", "domain": "aws.amazon.com", "slug": "aws", "category": "Cloud & Hosting"},
            {"name": "Shopify", "domain": "shopify.com", "category": "E-commerce"},
        ], indent=2))
        sys.exit(1)

    # Summary
    print(f"\n{'=' * 80}")
    print(f"DISCOVERED: {len(discovered)}/{len(discovered) + len(failed)}")
    if failed:
        print(f"FAILED: {len(failed)}")
        for name in failed:
            print(f"  - {name}")

    # Write output
    if args.output and discovered:
        with open(args.output, "w") as f:
            json.dumps(discovered, f, indent=2)
        print(f"\nEntries written to {args.output}")

    # Also print discovered entries for easy copy-paste
    if discovered:
        print(f"\n--- Catalog entries (copy to catalog.json) ---")
        for entry in discovered:
            print(json.dumps(entry))

    sys.exit(0 if discovered else 1)


if __name__ == "__main__":
    main()
