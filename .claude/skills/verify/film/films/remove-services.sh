# shellcheck shell=bash
# Removing several services in Settings, and one from the panel.
prepare() {
  open_panel; ax press onboarding-browse; ax wait "Service Catalog"
  for id in github figma linear stripe vercel; do
    ax focus catalog-search; ax key cmd-a; ax type "$id"; ax press "catalog-toggle-$id"
  done
  ax click Services --contains; ax wait "Add Custom..."; ax wait "Remove GitHub"
}

film() {
  scene settings "Remove three services"
  for name in Figma GitHub Linear; do
    ax click "Remove $name"; sleep 1
    # The old version asks.
    if has "Remove Service"; then ax press "Remove"; sleep 1; fi
  done
  sleep 1
  ax wait "Undo removing GitHub" --timeout 1
  scene settings "After removing them"
  sleep 1; ax click "Undo removing GitHub"
  ax wait "Remove GitHub" --timeout 2; sleep 2
  end_scene
  ax key cmd-w; open_panel; ax wait "Stripe, " --contains --timeout 30; sleep 5
  scene panel "Remove a service from the panel"
  ax rightclick service-row-stripe; sleep 1; ax click "Remove Stripe" --contains; sleep 2
  if has "Remove Stripe?"; then ax click "Remove"; sleep 2; fi
  ax wait "Removed Stripe" --timeout 1
  ax click "Undo removing Stripe"; ax wait service-row-stripe --timeout 1; sleep 2
}
