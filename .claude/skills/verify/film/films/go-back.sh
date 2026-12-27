# shellcheck shell=bash
# Going back from a service to the list: the footer slides in with the rest of the list.
prepare() { watch_openai; }

film() {
  open_panel; ax click service-row-openai; sleep 1
  scene panel "Go back to the list" 1
  ax click detail-back; sleep 1
  end_scene
  ax click service-row-openai; sleep 1
  ax click detail-back
  AT=$CLICKED scene panel "The same, 10 times slower" 0.1
  sleep 0.6
}
