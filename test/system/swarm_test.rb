require "application_system_test_case"

class SwarmTest < ApplicationSystemTestCase
  setup do
    Current.user = users(:one)
    AgentProfile.refresh_from_yaml!
    sign_in users(:one)
  end

  test "create mission → decompose → workers spawn → kanban shows live state → blocker surfaces" do
    skip "tmux missing" unless system("which tmux >/dev/null 2>&1")

    # Stub Swarm::TmuxBridge so we never actually spawn tmux from a test —
    # the supervisor isn't running and the bridge would hang on the UNIX
    # socket. We restore the originals in ensure so a teardown re-run
    # doesn't poison sibling tests.
    Swarm::TmuxBridge.singleton_class.alias_method(:_real_spawn, :spawn_worker)
    Swarm::TmuxBridge.singleton_class.alias_method(:_real_keys,  :send_keys)
    Swarm::TmuxBridge.singleton_class.alias_method(:_real_close, :close_worker)
    Swarm::TmuxBridge.define_singleton_method(:spawn_worker) { |a| { tmux_session_name: "mop-swarm-#{a.id}", fifo: "/tmp/x" } }
    Swarm::TmuxBridge.define_singleton_method(:send_keys)    { |_a, _d| nil }
    Swarm::TmuxBridge.define_singleton_method(:close_worker) { |_a| { ok: true } }

    LlmStubs.with_decomposition({
      decomposition_notes: "Two-step plan",
      assignments: [
        { agent_slug: "backend",  task: "Build the model", rationale: "Backend specialty", depends_on: [],     review_required: false },
        { agent_slug: "frontend", task: "Wire the UI",     rationale: "Frontend specialty", depends_on: [ 1 ], review_required: false }
      ]
    }) do
      visit new_swarm_mission_path
      fill_in "Title", with: "End-to-end test"
      fill_in "Goal",  with: "Ship the feature"
      choose "Auto"
      click_button "Create"

      # Wait for the redirect to the show page before reading from the DB.
      assert_text "End-to-end test"
      mission = SwarmMission.find_by!(title: "End-to-end test")
      Swarm::DecompositionJob.perform_now(mission)

      visit swarm_mission_path(mission)
      assert_text "Build the model"
      assert_text "Wire the UI"
    end

    mission = SwarmMission.find_by!(title: "End-to-end test")

    # Seed the output buffer with a blocker checkpoint then advance the
    # mission so the blocker propagates to the assignment row.
    first = mission.assignments.order(:id).first
    Swarm::OutputBuffer.singleton.instance_variable_get(:@buffers)[first.id] << <<~OUT
      ===HERMES CHECKPOINT===
      state_label: stuck
      runtime_state: {}
      files_changed: []
      commands_run: []
      result: null
      blocker: "Need credentials for the DB"
      next_action: null
      ===END CHECKPOINT===
    OUT
    mission.advance!

    visit swarm_mission_path(mission)
    assert_text(/Need credentials/i)

    visit swarm_kanban_path
    assert_text "Build the model"
  ensure
    if Swarm::TmuxBridge.singleton_class.method_defined?(:_real_spawn)
      Swarm::TmuxBridge.singleton_class.alias_method(:spawn_worker, :_real_spawn)
      Swarm::TmuxBridge.singleton_class.alias_method(:send_keys,    :_real_keys)
      Swarm::TmuxBridge.singleton_class.alias_method(:close_worker, :_real_close)
    end
  end
end
