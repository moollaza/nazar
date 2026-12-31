# shellcheck shell=bash
# What moves in the panel: history bars on the first open, a row that breaks and
# recovers, and the footer when everything works again.
prepare() {
  local name
  watch_openai
  open_panel
  for name in GitHub Stripe Vercel; do
    ax focus dashboard-filter; ax type "$name"
    ax press "Add $name, " --contains
    # An added service joins the list when the search is cleared.
    sleep 0.5; ax key escape
    ax wait "service-row-$(tr '[:upper:]' '[:lower:]' <<< "$name")" --timeout 30
  done
  sleep 3
  # The bars draw in once per launch.
  "$N" quit
  "$N" launch
  sleep 15
}

simulate() { ax rightclick "$1"; sleep 1; ax click "$2"; }

film() {
  # Point at things before each scene, so that both versions line up.
  ax statusitem --hover; sleep 1
  scene panel "The panel opens for the first time" 1
  ax statusitem; sleep 2.5
  end_scene
  ax rightclick service-row-stripe; sleep 1
  ax click "Simulate Major Outage"
  AT=$CLICKED scene panel "Stripe goes down (simulated)" 1
  sleep 2.5
  ax wait "Stripe, Major Outage" --contains
  end_scene
  ax rightclick service-row-stripe; sleep 1
  ax click "Reset to Operational"
  AT=$CLICKED scene panel "Stripe works again" 1
  sleep 3.5
  ax wait "All operational"
  end_scene
  simulate service-row-vercel "Simulate Degraded"; sleep 1.5
  ax rightclick service-row-vercel; sleep 1
  ax click "Reset to Operational"
  AT=$CLICKED scene panel "Vercel works again, 5 times slower" 0.2
  sleep 2
  end_scene
}
