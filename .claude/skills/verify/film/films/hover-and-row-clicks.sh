# shellcheck shell=bash
# Pointing at catalog rows and clicking their empty space, then at Ignore and Stop Ignoring.
prepare() {
  open_panel; ax press onboarding-browse; ax wait "Service Catalog"
  ax focus catalog-search; ax type "docr"; ax wait catalog-toggle-docraptor
}

film() {
  # Offsets from the search field, because the checkbox is wider in the new version.
  scene settings "Point at a service, then click its empty space"
  ax hover catalog-search --offset 60,52; sleep 2
  ax click catalog-search --offset 60,52
  ax wait "1 monitoring" --timeout 2; sleep 2
  end_scene
  ax focus catalog-search; ax key cmd-a; ax type "GitHub"
  ax press catalog-toggle-github; ax key cmd-w
  open_panel; ax wait "GitHub, " --contains --timeout 30; sleep 8
  ax rightclick service-row-github; sleep 1; ax click "Simulate Major Outage"
  ax wait "GitHub, Major Outage" --contains; sleep 1
  ax click service-row-github; ax wait incident-ignore; sleep 1
  scene panel "Point at Ignore, then at Stop Ignoring"
  ax hover incident-ignore --offset -90,0; sleep 1
  ax hover incident-ignore; sleep 2
  ax click incident-ignore; ax wait ignored-incidents; sleep 1
  ax click ignored-incidents; ax wait incident-stop-ignoring
  ax hover incident-stop-ignoring; sleep 3
}
