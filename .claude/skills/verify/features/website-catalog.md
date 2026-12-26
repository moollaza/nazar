# Website

`npm run build:site` builds usenazar.com into `dist/`, with the first catalog page already in the HTML. The catalog section then loads `catalog.json` in the browser and lets visitors page through, filter by category, and search the supported services. Each result links to the service's status page.

## Sub-features

- `web-hero` the homepage hero renders, its demo steps forward and back, and every Download button links to `/download`.
- `web-theme` the button in the header switches between auto, light, and dark, and the choice survives a reload. The privacy page has no button.
- `web-catalog-page` the catalog shows 30 services on desktop and 12 on mobile, with `Showing N of …` and a pager.
- `web-catalog-search` `#catalog-search` filters results; GitHub links to `https://www.githubstatus.com`.
- `web-catalog-empty` a query with no hits shows `No services match.` and a request link (`#catalog-empty-submit`).
- `web-catalog-category` a category chip narrows the list to that category.
- `web-catalog-error` if `catalog.json` fails to load, the first page of services stays and `Try again` appears.
- `web-services` `/services/` lists every catalog entry, by category.
- `web-report` `Request a service` and the wrong-info links open the matching GitHub issue form.
- `web-faq` the FAQ section opens and its text matches the FAQPage JSON-LD.
- `web-static` `/privacy` shows the privacy page, and an unknown address shows the 404 page.

## How to get to it (user POV)

- Open https://usenazar.com/ and scroll to `Browse the list of supported services`.
- Open https://usenazar.com/#services directly.
- `See all services` under the catalog opens https://usenazar.com/services/.

## Driving it with web-drive.cjs

Preconditions:

- `npm ci`, then `$S/web.sh up` and `$S/web.sh doctor` pass.

- **Home.** Run `node $S/web-drive.cjs home / 'attr:a:has-text("Download for macOS")@href=/download' shot:hero 'click:[aria-label="Next step"]' 'click:#theme-toggle' 'attr:html@data-theme=light' shot:theme 'click:#faq summary:has-text("What services are supported?")' 'see:We support any service whose status page' shot:faq`.
- **Paging.** Run `node $S/web-drive.cjs catalog '/#services' 'see:Browse the list of supported services' 'count:#catalog-list a=30' shot:initial 'click:#catalog-next' 'see:Page 2 of' 'click:#catalog-prev' 'see:Page 1 of'`. With `--mobile`, expect `12` in place of `30`.
- **Search hit.** Append `'fill:#catalog-search=GitHub' 'attr:#catalog-list a:has-text("GitHub")@href=https://www.githubstatus.com' shot:github`.
- **Empty state.** Append `'fill:#catalog-search=zzz-no-such-service' 'see:No services match.' 'count:#catalog-list a=0' shot:empty`.
- **Category.** Append `'fill:#catalog-search=' 'count:#catalog-list a=30' 'click:[data-category="AI & ML"]' 'count:#catalog-list a > span:last-child:text-is("AI & ML")=30' shot:category`. The last count passes only when every card on the page is in that category.
- **Full list.** Run `node $S/web-drive.cjs services /services/ "count:.categories li=$(python3 -c 'import json; print(len(json.load(open("Resources/catalog.json"))))')" shot:list`. Do not use `see:GitHub`: the `Report on GitHub` link matches it on an empty page.
- **Privacy.** Run `node $S/web-drive.cjs privacy /privacy.html shot:page`. The clean address and the 404 page need the preview deployment: `curl -s -o /dev/null -w '%{http_code}' <preview>/privacy` prints 200, and `<preview>/no-such-page` prints 404.
- **Regression suite.** `npm run test:visual` covers `web-catalog-error`, `web-report`, the Download links, the FAQ JSON-LD check, search, and the empty state. It does not press the pager or count `/services/`.

## Gotchas

- The hero demo auto-advances on a timer. Screenshots of it differ run to run; do not compare them pixel for pixel.
- `fill` on `#catalog-search` triggers a debounced filter. Use `count:` or `attr:` (which wait) after it, not an immediate `shot:`.
- After a catalog edit, run `python3 scripts/check-service-count.py` too. The site's `N+` figures come from it, not from this driver.
