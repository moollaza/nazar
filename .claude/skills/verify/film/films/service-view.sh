# shellcheck shell=bash
# One service's view: healthy, during an outage, and with the outage ignored.
prepare() { watch_openai; }

film() {
  scene panel "A healthy service"
  ax statusitem; sleep 1; ax click service-row-openai; sleep 3
  end_scene
  ax click detail-back; sleep 1; ax rightclick service-row-openai; sleep 1; ax click "Simulate Major Outage"; sleep 1
  scene panel "During an outage (simulated)"
  ax click service-row-openai; sleep 3
  scene panel "Ignore the incident"
  ax click incident-ignore; sleep 3
  ax click ignored-incidents; sleep 3
  ax wait "detail-updated" --timeout 1
}
