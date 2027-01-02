#!/usr/bin/env python3
"""Audit catalog.json — verify every service endpoint still works.

Run: python3 scripts/audit-catalog.py [--workers N] [--json PATH] [--quiet]
Exit code: 0 if all pass, 1 if any fail.

Entries are checked concurrently, and every failure is retried serially with
escalating backoff before being reported. A parallel sweep across ~1,900
third-party hosts always turns up hosts that simply throttled us; the retry
pass is what separates "this service is gone" from "we asked too fast" — and
it only does that if it actually waits. Retrying a rate-limited host the
instant the burst ends just re-reads the same 403.

Failures are classified, because they call for different responses:

    gone        404/410/DNS — the page is not there any more. Actionable.
    malformed   200 with the wrong shape — migrated platform, or a dead
                page still serving something. Actionable.
    blocked     401/403/429 — a WAF or challenge. The service may be
                perfectly healthy; we just cannot read it from here.
    unreachable TLS failures, timeouts, 5xx — transient or infrastructural.

Only `gone` and `malformed` are confident findings, and only they set a
non-zero exit code (`--fail-on any` overrides that). A `blocked` result from
CI in particular is as likely to be the GitHub Actions egress range being
scored as hostile as it is to be a real catalog problem: `jane`, `veeps` and
`site-availability` all 403 on the runner and answer 200 from elsewhere.
Blocked and unreachable entries are still printed and still written to
`--json`, so nothing is hidden — they just do not open an issue every Monday.
"""

import argparse
import gzip
import json
import pathlib
import re
import ssl
import sys
import time
import urllib.error
import urllib.request
from concurrent.futures import ThreadPoolExecutor

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import nazar_ua  # noqa: E402 — needs the sys.path line above

CATALOG = "Resources/catalog.json"

# Identical to the app's User-Agent (Services/StatusManager.swift). The audit
# only predicts what the app will see if it asks the way the app asks.
HEADERS = nazar_ua.HEADERS

# Failure kinds, ordered most to least actionable. See the module docstring.
KIND_GONE = "gone"
KIND_MALFORMED = "malformed"
KIND_BLOCKED = "blocked"
KIND_UNREACHABLE = "unreachable"

KIND_ORDER = [KIND_GONE, KIND_MALFORMED, KIND_BLOCKED, KIND_UNREACHABLE]

# Only these two say something about the catalog. A blocked or unreachable
# entry says something about the network between us and a third party, which
# is not a catalog defect and must not file a weekly issue about one.
CONFIDENT_KINDS = {KIND_GONE, KIND_MALFORMED}

KIND_LABEL = {
    KIND_GONE: "Gone (404/410/DNS) — the status page is no longer there",
    KIND_MALFORMED: "Wrong shape (200, unexpected payload) — likely migrated platform",
    KIND_BLOCKED: "Blocked (401/403/429) — could not read it; the service may be fine",
    KIND_UNREACHABLE: "Unreachable (TLS/timeout/5xx) — transient or infrastructural",
}

# Serial retry schedule, in seconds, applied between whole retry rounds. A
# rate-limited host needs seconds, not milliseconds, to forget about us.
RETRY_DELAYS = (3, 8, 20)


# Apple's two pages are client-rendered; their data lives in fixed feeds.
# Keep in step with AppleSystemStatus.feedURL(for:).
APPLE_FEEDS = {
    "https://www.apple.com/support/systemstatus": "https://www.apple.com/support/systemstatus/data/system_status_en_US.js",
    "https://developer.apple.com/system-status": "https://www.apple.com/support/systemstatus/data/developer/system_status_en_US.js",
}


# Keep in step with SlackStatus.currentURL.
SLACK_CURRENT = "https://slack-status.com/api/v2.0.0/current"


# History files the app reads apart from an entry's status, by base_url. Keep in
# step with Provider.historyFeed. AWS doesn't document its file.
AWS_HISTORY = "https://history-events-us-east-1-prod.s3.amazonaws.com/historyevents.json"
GOOGLE_CLOUD = "https://status.cloud.google.com"
SLACK_HISTORY = "https://slack-status.com/api/v2.0.0/history"


# The feed that sets AWS's status, and the files behind the app's service list.
# Keep in step with AWSStatus and AWSArea. AWS doesn't document the files.
AWS_FEED = "https://status.aws.amazon.com/rss/all.rss"
AWS_SERVICES = "https://servicedata-us-east-1-prod.s3.amazonaws.com/services.json"
AWS_CURRENT_EVENTS = "https://health.aws.amazon.com/public/currentevents"
LIVCK_STATUSES = {"operational", "degraded", "partial_outage", "major_outage", "under_maintenance", "unknown"}
LIVCK_SEVERITIES = ("minor", "major", "critical")
LIVCK_MAINTENANCE = ("scheduled", "in_progress", "completed", "cancelled")
AWS_AREAS = {"AF", "AP", "EU", "GC", "ME", "NA", "SA"}
AWS_AREA_BY_PREFIX = {
    "us": "NA", "ca": "NA", "mx": "NA", "eu": "EU", "ap": "AP", "me": "ME", "il": "ME", "sa": "SA", "af": "AF",
}
AWS_STATUS_SWIFT = pathlib.Path(__file__).resolve().parent.parent / "Services" / "AWSStatus.swift"


def aws_region_names():
    """The region ids in the app's name table, AWSRegion.names."""
    return set(re.findall(r'^\s+"([a-z-]+-\d+)": "', AWS_STATUS_SWIFT.read_text(encoding="utf-8"), re.M))


def aws_services_problem(services, events):
    """What the app would misread in AWS's service list or open events, or None."""
    if not isinstance(services, list) or not services or not all({"service", "service_name", "locale"} <= s.keys() for s in services):
        return "AWS service list has a new shape"
    named = aws_region_names()
    for s in services:
        region = s.get("region_id")
        if not region:
            if "GC" in s["locale"]:
                return f"AWS service {s['service']} is global and in GovCloud, which the app leaves out"
            continue
        if not s["service"].endswith("-" + region):
            return f"AWS service key {s['service']} doesn't end in its region"
        area = "GC" if region.startswith("us-gov-") else AWS_AREA_BY_PREFIX.get(region.split("-")[0])
        if s["locale"] != [area]:
            return f"AWS region {region} is in {s['locale']}, not {area}: update AWSRegion.area"
        if region not in named:
            return f"AWS region {region} ({s.get('region_name')}) has no name in AWSRegion.names"
    if not isinstance(events, list) or not all(
        "service" in e and ("impacted_services" in e or "status" in e) for e in events
    ):
        return "AWS current events have a new shape"
    # An event about one service has no impacted_services, only its own level.
    levels = [
        level
        for e in events
        for level in ([i.get("current") for i in e["impacted_services"].values()] if "impacted_services" in e else [e["status"]])
    ]
    if not all(level in ("0", "1", "2", "3") for level in levels):
        return "AWS current events have a new level"
    return None


def history_problem(entry, get):
    """What is wrong with the files the app reads apart from the entry's status, or None."""
    base = entry["base_url"].rstrip("/")
    if base == AWS_FEED:
        history = get(AWS_HISTORY)
        events = [e for group in history.values() for e in group] if isinstance(history, dict) else []
        if not events or not all({"arn", "summary", "event_log"} <= e.keys() for e in events):
            return "AWS history file has a new shape"
        if not all({"status", "timestamp"} <= u.keys() for e in events for u in e["event_log"]):
            return "AWS history updates have a new shape"
        return aws_services_problem(get(AWS_SERVICES), get(AWS_CURRENT_EVENTS))
    elif base.startswith(GOOGLE_CLOUD + "/"):
        if not all({"begin", "affected_products"} <= i.keys() for i in get(GOOGLE_CLOUD + "/incidents.json")):
            return "Google Cloud incidents.json has a new shape"
        products = {p["id"] for p in get(GOOGLE_CLOUD + "/products.json")["products"]}
        missing = [i for i in entry.get("component_ids", []) if i not in products]
        if missing:
            return f"component_ids not in Google Cloud products: {', '.join(missing)}"
    elif entry["type"] == "slack":
        if not all({"type", "status", "date_created"} <= i.keys() for i in get(SLACK_HISTORY)):
            return "Slack history has a new shape"
    return None


def endpoint(entry):
    base = entry["base_url"].rstrip("/")
    if entry["type"] == "apple":
        return APPLE_FEEDS.get(base, base)
    if entry["type"] == "slack":
        return SLACK_CURRENT
    if entry["type"] == "statusio":
        return f"https://api.status.io/1.0/status/{entry.get('page_id')}"
    if entry["type"] == "aws":
        return AWS_FEED
    return {
        "statuspage": base + "/api/v2/summary.json",
        "betterstack": base + "/index.json",
        "instatus": base + "/summary.json",
        "datadog": base + "/config.json",
        "pagerduty": base + "/api/impacted_services",
        "checkly": base + "/api/v1/summary.json",
        "livck": base + "/status.json",
    }.get(entry["type"], base)


def classify_transport_error(exc):
    """Map a transport exception onto a failure kind."""
    text = str(exc).lower()
    if "name or service not known" in text or "nodename nor servname" in text or "getaddrinfo" in text:
        return KIND_GONE
    return KIND_UNREACHABLE


def check(entry, ctx, timeout=20):
    """Return (ok, detail, kind).

    On success `detail` is a status string and `kind` is None. On failure
    `detail` is a human reason and `kind` is one of the KIND_* constants.
    """
    try:
        resp = urllib.request.urlopen(
            urllib.request.Request(endpoint(entry), headers=HEADERS), timeout=timeout, context=ctx
        )
        data = resp.read()

        def get(url):
            request = urllib.request.Request(url, headers={**HEADERS, "Accept-Encoding": "gzip"})
            with urllib.request.urlopen(request, timeout=timeout, context=ctx) as r:
                body = r.read()
            return json.loads(gzip.decompress(body) if body[:2] == b"\x1f\x8b" else body)

        problem = history_problem(entry, get)
        if problem:
            return False, problem, KIND_MALFORMED

        if entry["type"] == "aws" and not (len(entry.get("component_ids", [])) == 1 and set(entry["component_ids"]) <= AWS_AREAS):
            return False, "component_ids must be one AWS area code", KIND_MALFORMED

        # RSS/Atom entries serve a feed, not JSON.
        if entry["type"] in ("rss", "aws"):
            head = data[:400].lstrip()
            if head.startswith(b"<?xml") or b"<rss" in head or b"<feed" in head:
                return True, "feed", None
            return False, "Response is not an RSS/Atom feed", KIND_MALFORMED

        if entry["type"] == "apple":
            # The developer feed is JSONP: jsonCallback({...}) or jsonCallback({...});
            text = data.decode("utf-8-sig").strip()
            if text.startswith("jsonCallback("):
                text = text[len("jsonCallback("):].removesuffix(";")
                if not text.endswith(")"):
                    return False, "Unterminated jsonCallback( in Apple feed", KIND_MALFORMED
                text = text.removesuffix(")")
            feed = json.loads(text)
            if feed.get("drpost") is True:
                return False, "Apple feed shows disaster-recovery notice", KIND_UNREACHABLE
            services = feed.get("services")
            if not isinstance(services, list) or not services:
                return False, "Missing or empty services in Apple feed", KIND_MALFORMED
            return True, f"services={len(services)}", None

        j = json.loads(data)

        if entry["type"] == "statuspage":
            # Reject two lookalikes: pages that nest `status` inside `page`
            # (Instatus and similar), and unclaimed pages returning nulls.
            if not isinstance(j.get("page"), dict) or not isinstance(j.get("status"), dict):
                return False, "Missing or null page/status in JSON", KIND_MALFORMED
            # A scoped entry reads only its listed components, so one that
            # left the page would read as healthy if nothing checked it.
            on_page = {c.get("id") for c in j.get("components") or []}
            missing = [i for i in entry.get("component_ids", []) if i not in on_page]
            if missing:
                return False, f"component_ids not on page: {', '.join(missing)}", KIND_MALFORMED
            return True, f"indicator={j.get('status', {}).get('indicator', '?')}", None

        if entry["type"] in ("instatus", "checkly"):
            # Both nest `status` inside `page`, unlike Atlassian.
            page = j.get("page")
            if not isinstance(page, dict) or not isinstance(page.get("status"), str):
                return False, f"Missing page.status in {entry['type']} JSON", KIND_MALFORMED
            return True, f"status={page['status']}", None

        if entry["type"] == "livck":
            status = j.get("status")
            if not isinstance(status, dict) or not isinstance(j.get("components"), list):
                return False, "Missing status or components in LIVCK JSON", KIND_MALFORMED
            # The app shows a value it does not know as Unknown.
            unknown = {status.get("indicator"), *(c.get("status") for c in j["components"])} - LIVCK_STATUSES
            if unknown:
                return False, f"New LIVCK status: {', '.join(sorted(map(str, unknown)))}", KIND_MALFORMED
            for key, field, known in (("incidents", "severity", LIVCK_SEVERITIES), ("maintenances", "status", LIVCK_MAINTENANCE)):
                for event in j.get(key) or []:
                    if not isinstance(event, dict) or not isinstance(event.get("id"), str) or event.get(field) not in known:
                        return False, f"LIVCK {key} have a new shape", KIND_MALFORMED
            return True, f"status={status['indicator']} components={len(j['components'])}", None

        if entry["type"] == "statusio":
            result = j.get("result")
            overall = result.get("status_overall") if isinstance(result, dict) else None
            if not isinstance(overall, dict) or not isinstance(overall.get("status_code"), int):
                return False, "Missing status_overall.status_code in Status.io JSON", KIND_MALFORMED
            if not isinstance(result.get("status"), list):
                return False, "Missing component list in Status.io JSON", KIND_MALFORMED
            return True, f"status={overall['status_code']} components={len(result['status'])}", None

        if entry["type"] == "datadog":
            # Datadog pages carry no page-level rollup — `components` is the
            # status signal, and its absence means this is not a Datadog page.
            if not isinstance(j.get("components"), list):
                return False, "Missing components array in Datadog config.json", KIND_MALFORMED
            statuses = {c.get("status") for c in j["components"]}
            detail = f"components={len(j['components'])} statuses={','.join(sorted(x for x in statuses if x))}"
            return True, detail, None

        if entry["type"] == "pagerduty":
            # A healthy PagerDuty page returns an empty list, so the list's
            # presence (with the page id) is what identifies one.
            if not isinstance(j.get("impacted_services"), list) or "status_page_id" not in j:
                return False, "Missing impacted_services in PagerDuty JSON", KIND_MALFORMED
            return True, f"impacted={len(j['impacted_services'])}", None

        if entry["type"] == "slack":
            if not isinstance(j.get("status"), str) or not isinstance(j.get("active_incidents"), list):
                return False, "Missing status or active_incidents in Slack JSON", KIND_MALFORMED
            return True, f"status={j['status']} active={len(j['active_incidents'])}", None

        if entry["type"] == "betterstack":
            if "data" not in j or "attributes" not in j.get("data", {}):
                return False, "Missing data.attributes in JSON:API document", KIND_MALFORMED
            return True, f"aggregate_state={j['data']['attributes'].get('aggregate_state', '?')}", None

        return False, f"Unknown entry type: {entry['type']}", KIND_MALFORMED

    except json.JSONDecodeError:
        return False, "Response is not JSON (likely HTML)", KIND_MALFORMED
    except urllib.error.HTTPError as e:
        if e.code in (401, 403, 429, 451):
            return False, f"HTTP {e.code}", KIND_BLOCKED
        if e.code in (404, 410):
            return False, f"HTTP {e.code}", KIND_GONE
        return False, f"HTTP {e.code}", KIND_UNREACHABLE
    except urllib.error.URLError as e:
        return False, str(e.reason)[:80], classify_transport_error(e.reason)
    except Exception as e:  # noqa: BLE001 — any transport failure is a failure
        return False, str(e)[:80], classify_transport_error(e)


def retry_serially(suspects, ctx, rounds, quiet=False):
    """Re-check failures one at a time, waiting between rounds.

    Returns [(entry, reason, kind)] for the ones still failing. The waiting is
    the point: the parallel sweep is what rate-limits us, so retrying without
    a pause measures our own burst rather than the service.
    """
    pending = list(suspects)
    last = {}
    # A handful of failures can afford a second between requests; a few hundred
    # cannot, or the audit outruns its CI timeout.
    pacing = 1.0 if len(pending) <= 50 else 0.2

    for attempt, delay in enumerate(rounds, start=1):
        if not pending:
            break
        print(f"\nRetry {attempt}/{len(rounds)} — waiting {delay}s, then {len(pending)} serially...", flush=True)
        time.sleep(delay)
        still = []
        for entry in pending:
            ok, detail, kind = check(entry, ctx, timeout=30)
            if ok:
                if not quiet:
                    print(f"OK    {entry['name']:30s}  {detail} (recovered on retry {attempt})")
            else:
                last[entry["id"]] = (detail, kind)
                still.append(entry)
            time.sleep(pacing)
        pending = still

    return [(entry, *last[entry["id"]]) for entry in pending]


def main():
    ap = argparse.ArgumentParser()
    # Twelve workers across ~1,900 third-party hosts is a lot of simultaneous
    # load for hosts sharing a WAF; six still finishes well inside CI's budget.
    ap.add_argument("--workers", type=int, default=6, help="concurrent requests (default 6)")
    ap.add_argument("--retries", type=int, default=len(RETRY_DELAYS),
                    help=f"serial retry rounds for failures (default {len(RETRY_DELAYS)})")
    ap.add_argument("--json", dest="json_out", help="write failures to this path as JSON")
    ap.add_argument("--fail-on", choices=("confident", "any"), default="confident",
                    help="exit non-zero on confident findings only (default) or on any failure")
    ap.add_argument("--quiet", action="store_true", help="print only failures and the summary")
    args = ap.parse_args()

    with open(CATALOG) as f:
        catalog = json.load(f)

    ctx = ssl.create_default_context()

    with ThreadPoolExecutor(max_workers=args.workers) as pool:
        results = list(pool.map(lambda e: (e, *check(e, ctx)), catalog))

    if not args.quiet:
        for entry, ok, detail, _kind in results:
            if ok:
                print(f"OK    {entry['name']:30s}  {detail}")

    suspects = [entry for entry, ok, _, _ in results if not ok]

    rounds = RETRY_DELAYS[: max(args.retries, 0)]
    failed = retry_serially(suspects, ctx, rounds, quiet=args.quiet) if suspects else []

    by_kind = {kind: [] for kind in KIND_ORDER}
    for entry, reason, kind in failed:
        by_kind.setdefault(kind or KIND_UNREACHABLE, []).append((entry, reason))

    confident = [f for f in failed if (f[2] or KIND_UNREACHABLE) in CONFIDENT_KINDS]

    passed = len(catalog) - len(failed)
    print(f"\n{'=' * 60}")
    print(f"PASSED: {passed}/{len(catalog)}")

    if args.json_out:
        with open(args.json_out, "w") as f:
            json.dump(
                [
                    {
                        "id": e["id"],
                        "name": e["name"],
                        "base_url": e["base_url"],
                        "type": e["type"],
                        "reason": reason,
                        "kind": kind or KIND_UNREACHABLE,
                    }
                    for e, reason, kind in failed
                ],
                f,
                indent=1,
            )

    if failed:
        print(f"FAILED: {len(failed)} ({len(confident)} confident)")
        for kind in KIND_ORDER:
            group = by_kind.get(kind) or []
            if not group:
                continue
            print(f"\n{KIND_LABEL[kind]}")
            for entry, reason in group:
                print(f"  - {entry['name']}: {reason}")
        if by_kind.get(KIND_BLOCKED):
            print(
                "\nNote: a 401/403 seen only from CI is as likely to be the GitHub Actions\n"
                "egress range hitting a shared WAF as it is a real catalog problem. Re-check\n"
                "those from another network before touching the entry."
            )
        if args.fail_on == "any" or confident:
            sys.exit(1)
        print("\nNo confident findings — nothing here is a catalog defect. Exiting 0.")
        sys.exit(0)

    print("All services verified.")
    sys.exit(0)


if __name__ == "__main__":
    main()
