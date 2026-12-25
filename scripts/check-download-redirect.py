#!/usr/bin/env python3
"""Check that usenazar.com/download points at the DMG release.sh uploads.

Every website Download button links /download, which website/_redirects sends
to releases/latest/download/<name>. If release.sh renames the DMG, that link
404s from the next release on, so the two names must match. A page that links
a GitHub release page instead skips the direct download, so that fails too.

Usage:
  python3 scripts/check-download-redirect.py   # exit 1 on a mismatch
"""

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
RELEASE_SCRIPT = ROOT / "scripts" / "release.sh"
REDIRECTS = ROOT / "website" / "_redirects"
WEBSITE = ROOT / "website"
LATEST = "https://github.com/moollaza/nazar/releases/latest/download/"
RELEASE_PAGES = "github.com/moollaza/nazar/releases"


def main() -> int:
    name = re.search(r'^DMG_NAME="([^"$]+)"$', RELEASE_SCRIPT.read_text(), re.M)
    if not name:
        print(f"✗ {RELEASE_SCRIPT.name}: DMG_NAME must be a fixed name, not one with the version in it")
        return 1
    expected = LATEST + name.group(1)

    target = re.search(r"^/download\s+(\S+)\s+302$", REDIRECTS.read_text(), re.M)
    if not target or target.group(1) != expected:
        found = target.group(1) if target else "no /download rule"
        print(f"✗ website/_redirects: /download should 302 to {expected}, found {found}")
        return 1

    pages = [page.name for page in sorted(WEBSITE.rglob("*.html")) if RELEASE_PAGES in page.read_text()]
    if pages:
        print(f"✗ {', '.join(pages)}: link /download, not a GitHub release page")
        return 1

    print(f"✓ /download -> {expected}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
