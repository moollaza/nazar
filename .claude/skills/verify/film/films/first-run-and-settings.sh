# shellcheck shell=bash
# First run, the detail filter, the catalog search, and adding a custom service.
film() {
  scene panel "First run"
  open_panel; sleep 3
  if ticked OpenAI 0; then ax click OpenAI; sleep 1; fi
  ax click "Watch " --contains
  ax wait service-row-openai --timeout 30; sleep 5
  scene panel "Open a service and filter its components"
  ax click service-row-openai; sleep 3
  ax focus detail-filter; ax type co; sleep 2; ax key escape; sleep 2
  end_scene
  has detail-back && ax press detail-back
  open_panel; ax press "Settings and more"; sleep 1; ax press "Browse Catalog"; ax wait "Service Catalog"; sleep 2
  scene settings "Search the catalog"
  ax focus catalog-search; ax type git; sleep 3
  end_scene
  ax click Services --contains; sleep 1; ax click "Add Custom..."; ax wait "Add Custom Service"; sleep 1
  scene sheet "Add a custom service"
  ax focus custom-service-name; ax type "Cloudflare test"
  ax focus custom-service-url; ax type "https://www.cloudflarestatus.com"; sleep 1
  # On by default: Add would open a GitHub issue form in the browser.
  ax press "Suggest this service for the built-in catalog"; sleep 1
  ax key return; sleep 3
}
