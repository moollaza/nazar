# shellcheck shell=bash
# An outage on one service, muting it, and the recovery.
prepare() { watch_openai; }

film() {
  scene panel "Everything is working"
  ax statusitem; sleep 2
  scene panel "OpenAI goes down (simulated)"
  ax rightclick service-row-openai; sleep 1; ax click "Simulate Major Outage"; sleep 3
  scene panel "Mute it"
  ax rightclick service-row-openai; sleep 1; ax click "Mute Notifications"; sleep 1
  ax hover "Settings and more"; sleep 3
  scene icon "The menu bar tooltip"
  ax key escape; sleep 0.7; ax statusitem --hover; sleep 4
  scene panel "Reset the outage"
  ax statusitem; sleep 1; ax rightclick service-row-openai; sleep 1; ax click "Reset to Operational"; sleep 3
}
