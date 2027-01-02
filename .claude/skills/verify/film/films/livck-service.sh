# shellcheck shell=bash
# united hoster, whose status page runs on LIVCK: adding it, its service view, and the Type menu for a custom service.
film() {
  open_panel; ax focus dashboard-filter; ax type "united hoster"; ax wait "Add united hoster, " --contains
  scene panel "Add united hoster from the catalog"
  ax click "Add united hoster, " --contains --offset 60,0
  ax wait "united hoster, Added, " --contains --timeout 5; sleep 6
  end_scene
  ax focus dashboard-filter; ax key escape; ax wait service-row-united-hoster-gmbh
  scene panel "Open united hoster"
  ax click service-row-united-hoster-gmbh; ax wait detail-back; sleep 3
  ax wait "Frankfurt 1" --contains --timeout 10; sleep 2
  end_scene
  ax press "detail-back"; ax press "Settings and more"; ax press "Add Custom Status Page…"; ax wait "Add Custom..."
  ax press "Add Custom..."; ax wait "Add Custom Service"
  scene settings "The types a custom service can have"
  ax press "Statuspage or incident.io"; sleep 3
  ax press "LIVCK"; sleep 2
}
