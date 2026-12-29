# shellcheck shell=bash
# First-run rows, then adding services from the panel's search: pointing at a row, clicking it, undoing, and double-clicking.
film() {
  open_panel
  scene panel "First run: point at a service"
  ax hover OpenAI --offset 20,0; sleep 3
  end_scene
  ax focus dashboard-filter; ax type "na"; ax wait "Add Nabla, " --contains
  scene panel "Point at a catalog row, then click its empty space"
  ax hover "Add Nabla, " --contains --offset 60,0; sleep 2
  ax click "Add Nabla, " --contains --offset 60,0
  ax wait "Nabla, Added, " --contains --timeout 5; sleep 3
  end_scene
  ax click "Nabla, Added" --contains --offset 165,0; ax wait "Add Nabla, " --contains
  ax hover "No monitored service matches" --contains
  scene panel "Double-click Add on Nabla"
  ax hover "Add Nabla, " --contains --offset 165,0; sleep 1
  ax doubleclick "Add Nabla, " --contains --offset 165,0; sleep 4
  scene panel "Undo, which is new"
  ax click "Nabla, Added" --contains --offset 165,0
  ax wait "Add Nabla, " --contains; sleep 2
}
