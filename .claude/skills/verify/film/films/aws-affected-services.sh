# shellcheck shell=bash
# The services that an open AWS event affects. AWS's Middle East regions have had one since March 2026:
# when it ends, use an area with an open event.
prepare() {
  open_panel; ax press onboarding-browse; ax wait "Service Catalog"
  ax focus catalog-search; ax type "aws"; ax press catalog-toggle-aws-me; ax wait "1 monitoring"
  ax key cmd-w
}

film() {
  open_panel; ax click service-row-aws-me; ax wait aws-region-me-south-1 --timeout 30; sleep 5
  scene panel "The services an open event affects in Bahrain"
  if ax find aws-region-me-south-1 | grep -q Collapsed; then ax press aws-region-me-south-1; fi
  sleep 3
  ax wait " of " --contains --timeout 5
}
