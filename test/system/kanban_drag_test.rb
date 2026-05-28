require "application_system_test_case"

# Covers the kanban Stimulus controller (app/javascript/controllers/
# kanban_controller.js) after the silent-desync fix: a server-rejected (or
# network-failed) transition PATCH must revert the card to its original column.
#
# Harness limitation: sortablejs is pinned to a remote CDN (esm.sh) in
# config/importmap.rb, and the test suite blocks external network access
# (WebMock.disable_net_connect!), so the kanban controller's `import Sortable`
# fails in headless Chrome and the controller never connects — a real
# pointer-drag or a direct call into the controller instance is therefore not
# reproducible in this harness. We assert the server-rendered wiring/markup the
# revert logic depends on (column state params, per-card assignment ids); the
# revert-on-!ok / revert-on-throw branch itself is verified by reading
# kanban_controller.js and is exercised manually / would need a JS unit runner.
class KanbanDragTest < ApplicationSystemTestCase
  setup do
    Current.user = users(:one)
    AgentProfile.refresh_from_yaml!
    sign_in users(:one)
  end

  test "kanban renders the drag-and-drop wiring and one card per assignment" do
    mission = swarm_missions(:alpha)
    pending = mission.assignments.create!(
      agent_profile: agent_profiles(:backend), task: "Pending work", state: :pending
    )
    running = mission.assignments.create!(
      agent_profile: agent_profiles(:frontend), task: "Running work", state: :running
    )

    visit swarm_kanban_path

    assert_selector "[data-controller='kanban']"
    assert_selector ".kanban__column[data-kanban-state-param='pending']"
    assert_selector ".kanban__column[data-kanban-state-param='running']"

    assert_selector ".kanban__card[data-assignment-id='#{pending.id}']", text: "Pending work"
    assert_selector ".kanban__card[data-assignment-id='#{running.id}']", text: "Running work"
  end

  test "each card and column carries the identifiers the revert logic relies on" do
    mission = swarm_missions(:alpha)
    card = mission.assignments.create!(
      agent_profile: agent_profiles(:backend), task: "Revert me", state: :pending
    )

    visit swarm_kanban_path

    # kanban_controller.js#revert re-homes the card by its original column
    # (evt.from) and oldIndex; for that to work the card must be addressable by
    # assignment id and live inside a state-tagged column with a drop target.
    card_el = find(".kanban__card[data-assignment-id='#{card.id}']")
    assert card_el.present?
    within ".kanban__column[data-kanban-state-param='pending']" do
      assert_selector "[data-kanban-target='column']"
      assert_selector ".kanban__card[data-assignment-id='#{card.id}']"
    end
  end
end
