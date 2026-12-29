# shellcheck shell=bash
# What Settings says about notifications.
prepare() {
  open_panel; ax press "Settings and more"; ax press "Settings…"; ax wait "Browse Catalog"
}

film() {
  # Adding a service makes macOS ask, so this comes first.
  ax click "Preferences"; ax wait "28-day strip"
  scene settings "Preferences, before macOS has asked about notifications"
  ax scroll "28-day strip"; sleep 5
  ax wait "Send notifications on status changes" --timeout 1
}
