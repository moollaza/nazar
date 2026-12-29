# AWS by area

AWS is one catalog entry for everything (`aws`) and one for each of its seven areas (`aws-na`, `aws-eu`, and so on). An area's detail view lists its services by region, with a search. The rules are in the AWS part of `CLAUDE.md`.

## Sub-features

- `aws-areas` ticking `Amazon Web Services` replaces the monitored areas. Their checkboxes then show ticked and disabled, with `Included in Amazon Web Services`. Unticking it brings the areas back while Settings stays open. **[scripted]**
- `aws-detail` the detail view lists the regions (`aws-region-<code>`, and `aws-region-global`), closed when nothing is wrong. Pressing one lists its services. The search finds regions by name or code, and services by name. **[scripted]**
- `aws-panel-add` the panel's filter offers the areas under `Add from Catalog`. Once `Amazon Web Services` is monitored, it offers `Choose areas in Settings…` instead.
- `aws-event` an open event opens its region (with several regions affected, only if at most 10 services are), lists the affected services with their level, and sends one notification however many monitored areas it affects.

## How to get to it (user POV)

- Settings > `Catalog`, search `aws`.
- Dashboard panel, type `aws` in the filter.
- Click an AWS row in the panel for the regions.

## Driving it with nazar-app.sh

Preconditions:

- Baseline. Network reaches `status.aws.amazon.com` and `servicedata-us-east-1-prod.s3.amazonaws.com`.

- **Areas.** In Settings > Catalog, search `aws`. Run `ax press catalog-toggle-aws-eu`, `ax press catalog-toggle-aws-ap`, `ax wait "2 monitoring"`. Run `ax press catalog-toggle-aws`: the count is `1 monitoring`, and `ax find catalog-toggle-aws-eu` shows `"1"` and `[disabled]`. Clicking that row changes nothing. Press `catalog-toggle-aws` again: `2 monitoring`. `shot aws-included`.
- **Regions.** Open the panel, run `ax click service-row-aws-eu`, `ax wait aws-region-eu-west-1 --timeout 30`. Run `ax press aws-region-eu-west-1`, `ax wait "API Gateway" --contains`. `shot aws-region`. Run `ax focus detail-filter`, `ax type "frankfurt"`: `aws-region-eu-central-1` stays and `aws-region-eu-west-1` goes.
- **Event.** Only a real AWS event shows this. With none open, report `aws-event` as not verified; `AWSAreaTests` covers the rules.

## Gotchas

- `Simulate Major Outage` changes only the row's status. The regions still show what AWS reports.
- `Couldn't load the list of services.` means `services.json` failed. The row's status does not depend on it.
