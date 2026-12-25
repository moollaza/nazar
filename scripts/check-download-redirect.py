#!/usr/bin/env python3
"""Check that usenazar.com/download and /appcast.xml point at release.sh's files.

Every website Download button links /download, which website/_redirects sends
to releases/latest/download/<name>. If release.sh renames the DMG, that link
404s from the next release on, so the two names must match. Installed copies
poll /appcast.xml, which must send them to appcast.xml. A page that links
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
    targets = {"/download": LATEST + name.group(1), "/appcast.xml": LATEST + "appcast.xml"}

    for path, expected in targets.items():
        target = re.search(rf"^{re.escape(path)}\s+(\S+)\s+302$", REDIRECTS.read_text(), re.M)
        if not target or target.group(1) != expected:
            found = target.group(1) if target else f"no {path} rule"
            print(f"✗ website/_redirects: {path} should 302 to {expected}, found {found}")
            return 1

    pages = [page.name for page in sorted(WEBSITE.rglob("*.html")) if RELEASE_PAGES in page.read_text()]
    if pages:
        print(f"✗ {', '.join(pages)}: link /download, not a GitHub release page")
        return 1

    for path, expected in targets.items():
        print(f"✓ {path} -> {expected}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
