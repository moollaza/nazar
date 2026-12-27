# shellcheck shell=bash
# A service with several real incidents: their count, closing the list, the link
# to one, and the numbers above the components. Needs open incidents on SERVICE.
SERVICE=serpapi

prepare() {
  watch_openai
  open_panel; ax focus dashboard-filter; ax type "$SERVICE"; ax press "Add SerpApi, " --contains
  ax key escape; ax wait "service-row-$SERVICE" --timeout 30; sleep 8
}

film() {
  scene panel "Open a service with several incidents"
  ax click "service-row-$SERVICE"; sleep 4
  ax wait incident-view --timeout 1
  ax hover incident-view; sleep 2
  scene panel "Click the Active Incidents heading"
  ax click active-incidents; sleep 4
  ax wait "Issues (" --contains --timeout 1
  scene panel "Search the components"
  ax focus detail-filter; ax type "maps"; sleep 2
  ax click "All (" --contains; sleep 4
}
