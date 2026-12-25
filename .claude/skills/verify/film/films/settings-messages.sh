# shellcheck shell=bash
# What Settings says about notifications, and when you remove a service you added yourself.
prepare() {
  open_panel; ax press "Settings and more"; ax press "Settings…"; ax wait "Monitored Services"
}

film() {
  # Adding a service makes macOS ask, so this comes first.
  ax click "Preferences"; ax wait "28-day strip"
  scene settings "Preferences, before macOS has asked about notifications"
  ax scroll "28-day strip"; sleep 5
  ax wait "Send notifications on status changes" --timeout 1
  end_scene
  ax click "Services"; ax click "Add Custom..."; ax wait "Add Custom Service"
  ax focus custom-service-name; ax type "Example"
  ax focus custom-service-url; ax type "https://www.cloudflarestatus.com"
  # On by default: Add would open a GitHub issue form in the browser.
  ax press "Suggest this service for the built-in catalog"
  ax key return; ax wait "Example"; sleep 1
  scene settings "Remove a service you added yourself"
  sleep 1; ax click "Remove service"; ax wait "Remove Service"; sleep 4
  ax wait "You'll need its URL" --contains --timeout 1
  ax press "Cancel"; sleep 1
}
