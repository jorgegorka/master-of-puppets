require "test_helper"

class SwarmMission::AdvanceableTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  setup do
    Current.user = users(:one)
    AgentProfile.refresh_from_yaml!
  end

  teardown { Swarm::OutputBuffer.instance_variable_set(:@singleton, nil) }

  def push_output(asg, text)
    Swarm::OutputBuffer.singleton.instance_variable_get(:@buffers)[asg.id] << text
  end

  test "advance! parses a checkpoint and creates a SwarmCheckpoint row" do
    mission = swarm_missions(:alpha); mission.update!(state: :executing)
    asg = SwarmAssignment.create!(swarm_mission: mission,
                                  agent_profile: AgentProfile.find_by!(slug: "backend"),
                                  task: "T", state: :running)
    push_output(asg, <<~OUT)
      ===HERMES CHECKPOINT===
      state_label: working
      runtime_state: { step: 1 }
      files_changed: ["a.rb"]
      commands_run: []
      result: "Made progress"
      blocker: null
      next_action: "Keep going"
      ===END CHECKPOINT===
    OUT

    assert_difference -> { asg.checkpoints.count }, 1 do
      mission.advance!
    end
    cp = asg.checkpoints.last
    assert_equal "working", cp.state_label
    assert_predicate asg.reload, :running?
  end

  test "advance! detects blocker -> assignment.block! + mission flips to :blocked" do
    mission = swarm_missions(:alpha); mission.update!(state: :executing)
    asg = SwarmAssignment.create!(swarm_mission: mission,
                                  agent_profile: AgentProfile.find_by!(slug: "backend"),
                                  task: "T", state: :running)
    push_output(asg, <<~OUT)
      ===HERMES CHECKPOINT===
      state_label: stuck
      runtime_state: {}
      files_changed: []
      commands_run: []
      result: null
      blocker: "Need credentials"
      next_action: null
      ===END CHECKPOINT===
    OUT
    mission.advance!
    assert_predicate asg.reload, :blocked?
    assert_predicate mission.reload, :blocked?
  end

  test "advance! completes assignment + completes mission once all assignments resolve" do
    mission = swarm_missions(:alpha); mission.update!(state: :executing)
    asg = SwarmAssignment.create!(swarm_mission: mission,
                                  agent_profile: AgentProfile.find_by!(slug: "backend"),
                                  task: "T", state: :running)
    push_output(asg, <<~OUT)
      ===HERMES CHECKPOINT===
      state_label: done
      runtime_state: {}
      files_changed: []
      commands_run: []
      result: "All wrapped up"
      blocker: null
      next_action: null
      ===END CHECKPOINT===
    OUT
    with_singleton_method(Swarm::TmuxBridge, :close_worker, ->(_a) { nil }) do
      mission.advance!
    end
    assert_predicate asg.reload, :completed?
    assert_predicate mission.reload, :complete?
  end

  test "advance! completes assignment when worker emits state_label: complete (synonym for done)" do
    mission = swarm_missions(:alpha); mission.update!(state: :executing)
    asg = SwarmAssignment.create!(swarm_mission: mission,
                                  agent_profile: AgentProfile.find_by!(slug: "backend"),
                                  task: "T", state: :running)
    push_output(asg, <<~OUT)
      ===HERMES CHECKPOINT===
      state_label: complete
      runtime_state: {}
      files_changed: []
      commands_run: []
      result: "Review finished"
      blocker: null
      next_action: "No further action"
      ===END CHECKPOINT===
    OUT
    with_singleton_method(Swarm::TmuxBridge, :close_worker, ->(_a) { nil }) do
      mission.advance!
    end
    assert_predicate asg.reload, :completed?
  end

  test "advance! with all assignments failed reaches :failed (not :complete) and emits swarm_mission_failed event" do
    mission = swarm_missions(:alpha); mission.update!(state: :executing)
    SwarmAssignment.create!(swarm_mission: mission,
                            agent_profile: AgentProfile.find_by!(slug: "backend"),
                            task: "T", state: :failed)

    with_singleton_method(Swarm::TmuxBridge, :close_worker, ->(_a) { nil }) do
      mission.advance!
    end

    assert_predicate mission.reload, :failed?
    assert_not mission.complete?, "all-failed mission must not be mislabelled :complete"
    assert_equal "swarm_mission_failed", mission.events.last.action
    assert_equal 1, SwarmEvent.where(swarm_mission: mission, kind: "failed").count
  end

  test "advance! with a mix of completed and failed assignments reaches :complete" do
    mission = swarm_missions(:alpha); mission.update!(state: :executing)
    SwarmAssignment.create!(swarm_mission: mission,
                            agent_profile: AgentProfile.find_by!(slug: "backend"),
                            task: "ok", state: :completed)
    SwarmAssignment.create!(swarm_mission: mission,
                            agent_profile: AgentProfile.find_by!(slug: "frontend"),
                            task: "nope", state: :failed)

    with_singleton_method(Swarm::TmuxBridge, :close_worker, ->(_a) { nil }) do
      mission.advance!
    end

    assert_predicate mission.reload, :complete?
  end

  test "advance! with a completed assignment flagged review_required enters :reviewing, not :complete" do
    mission = swarm_missions(:alpha); mission.update!(state: :executing)
    SwarmAssignment.create!(swarm_mission: mission,
                            agent_profile: AgentProfile.find_by!(slug: "backend"),
                            task: "T", state: :completed, review_required: true)

    with_singleton_method(Swarm::TmuxBridge, :close_worker, ->(_a) { nil }) do
      mission.advance!
    end

    assert_predicate mission.reload, :reviewing?
    assert_equal 1, SwarmEvent.where(swarm_mission: mission, kind: "reviewing").count
  end

  test "advance! moves a :reviewing mission to :complete once review_required flags are cleared" do
    mission = swarm_missions(:alpha); mission.update!(state: :executing)
    asg = SwarmAssignment.create!(swarm_mission: mission,
                                  agent_profile: AgentProfile.find_by!(slug: "backend"),
                                  task: "T", state: :completed, review_required: true)
    with_singleton_method(Swarm::TmuxBridge, :close_worker, ->(_a) { nil }) do
      mission.advance!
    end
    assert_predicate mission.reload, :reviewing?

    asg.update!(review_required: false)
    mission.advance!
    assert_predicate mission.reload, :complete?
  end

  test "apply_stanza skips post-completion stanzas when buffer contains two checkpoints and first is done" do
    mission = swarm_missions(:alpha); mission.update!(state: :executing)
    asg = SwarmAssignment.create!(swarm_mission: mission,
                                  agent_profile: AgentProfile.find_by!(slug: "backend"),
                                  task: "T", state: :running)
    push_output(asg, <<~OUT)
      ===HERMES CHECKPOINT===
      state_label: done
      runtime_state: {}
      files_changed: []
      commands_run: []
      result: "Finished first"
      blocker: null
      next_action: null
      ===END CHECKPOINT===
      Some trailing worker output between stanzas.
      ===HERMES CHECKPOINT===
      state_label: stale_followup
      runtime_state: {}
      files_changed: []
      commands_run: []
      result: "Should be ignored"
      blocker: null
      next_action: null
      ===END CHECKPOINT===
    OUT

    with_singleton_method(Swarm::TmuxBridge, :close_worker, ->(_a) { nil }) do
      mission.advance!
    end

    assert_equal 1, asg.checkpoints.count,
                 "expected only one checkpoint (pre-completion), got #{asg.checkpoints.count}"
    assert_equal 1, SwarmEvent.where(kind: "checkpoint", swarm_assignment: asg).count,
                 "expected only one checkpoint SwarmEvent, got #{SwarmEvent.where(kind: "checkpoint", swarm_assignment: asg).count}"
    assert_predicate asg.reload, :completed?
  end

  test "advance! recovers a stale assignment from tmux pane scrollback when the FIFO has lost data" do
    mission = swarm_missions(:alpha); mission.update!(state: :executing)
    asg = nil
    t0 = Time.current.change(usec: 0)
    travel_to(t0) do
      asg = SwarmAssignment.create!(swarm_mission: mission,
                                    agent_profile: AgentProfile.find_by!(slug: "backend"),
                                    task: "T", state: :running)
    end

    # Pane scrollback as Claude Code's Ink TUI renders it: indented by 2 spaces.
    pane_text = <<~PANE
        ===HERMES CHECKPOINT===
        state_label: done
        runtime_state: {}
        files_changed: []
        commands_run: []
        result: "Worker finished while FIFO was disconnected"
        blocker: null
        next_action: null
        ===END CHECKPOINT===
    PANE

    travel_to(t0 + 6.minutes) do
      with_singleton_method(Swarm::TmuxBridge, :capture, ->(_a, **) { pane_text }) do
        with_singleton_method(Swarm::TmuxBridge, :close_worker, ->(_a) { nil }) do
          mission.advance!
        end
      end
    end

    assert_predicate asg.reload, :completed?
    assert_equal 1, asg.checkpoints.count
    assert_equal "done", asg.checkpoints.first.state_label
    assert_equal 1, SwarmEvent.where(kind: "scrollback_recovered", swarm_assignment: asg).count
  end

  test "advance! pane recovery dedupes checkpoints already recorded (idempotent)" do
    mission = swarm_missions(:alpha); mission.update!(state: :executing)
    asg = nil
    t0 = Time.current.change(usec: 0)
    travel_to(t0) do
      asg = SwarmAssignment.create!(swarm_mission: mission,
                                    agent_profile: AgentProfile.find_by!(slug: "backend"),
                                    task: "T", state: :running)
    end

    pane_text = <<~PANE
      ===HERMES CHECKPOINT===
      state_label: working
      runtime_state: { step: 1 }
      files_changed: []
      commands_run: []
      result: "Already recorded"
      blocker: null
      next_action: "Keep going"
      ===END CHECKPOINT===
    PANE

    # Pre-seed: this stanza has already been applied (e.g. via a successful FIFO
    # drain on a previous tick). Recovery must not duplicate it.
    pre_existing_raw = SwarmCheckpoint.parse(pane_text).first[:raw]
    asg.checkpoints.create!(state_label: "working", runtime_state: { "step" => 1 },
                            files_changed: [], commands_run: [],
                            result: "Already recorded", blocker: nil,
                            next_action: "Keep going", raw: pre_existing_raw)

    travel_to(t0 + 6.minutes) do
      with_singleton_method(Swarm::TmuxBridge, :capture, ->(_a, **) { pane_text }) do
        assert_no_difference -> { asg.checkpoints.count } do
          mission.advance!
        end
      end
    end

    assert_equal 0, SwarmEvent.where(kind: "scrollback_recovered", swarm_assignment: asg).count
  end

  test "advance! does not capture pane when assignment is fresh (FIFO drain succeeded)" do
    mission = swarm_missions(:alpha); mission.update!(state: :executing)
    asg = SwarmAssignment.create!(swarm_mission: mission,
                                  agent_profile: AgentProfile.find_by!(slug: "backend"),
                                  task: "T", state: :running)

    capture_calls = 0
    with_singleton_method(Swarm::TmuxBridge, :capture, ->(_a, **) { capture_calls += 1; "" }) do
      mission.advance!
    end
    assert_equal 0, capture_calls, "pane capture should be skipped while assignment is fresh"
  end

  test "advance! flags stale running assignments with a SwarmEvent (one per stale window)" do
    mission = swarm_missions(:alpha); mission.update!(state: :executing)
    asg = nil

    t0 = Time.current.change(usec: 0)
    travel_to(t0) do
      asg = SwarmAssignment.create!(swarm_mission: mission,
                                    agent_profile: AgentProfile.find_by!(slug: "backend"),
                                    task: "T", state: :running)
    end

    # 6 min later, no activity has happened → first stale flag.
    travel_to(t0 + 6.minutes) do
      assert_difference -> { SwarmEvent.where(kind: "stale").count }, 1 do
        mission.advance!
      end
    end

    # 7 min: still no activity since the last flag → no duplicate.
    travel_to(t0 + 7.minutes) do
      assert_no_difference -> { SwarmEvent.where(kind: "stale").count } do
        mission.advance!
      end
    end

    # 10 min: worker wakes up, transcript bumps updated_at past the flag.
    travel_to(t0 + 10.minutes) do
      asg.append_transcript!("fresh activity")
    end

    # 16 min: gone stale again on a fresh activity window → re-flag once.
    travel_to(t0 + 16.minutes) do
      assert_difference -> { SwarmEvent.where(kind: "stale").count }, 1 do
        mission.advance!
      end
    end
  end

  test "advance! does not flag blocked assignments as stale (awaiting operator is its own signal)" do
    mission = swarm_missions(:alpha); mission.update!(state: :executing)
    asg = SwarmAssignment.create!(swarm_mission: mission,
                                  agent_profile: AgentProfile.find_by!(slug: "backend"),
                                  task: "T", state: :blocked, block_reason: "Need creds")
    asg.update_columns(updated_at: 30.minutes.ago)

    assert_no_difference -> { SwarmEvent.where(kind: "stale").count } do
      mission.advance!
    end
  end

  test "advance! recovers a :blocked mission to :executing once the last blocked assignment is cleared" do
    mission = swarm_missions(:alpha); mission.update!(state: :blocked)
    SwarmAssignment.create!(swarm_mission: mission,
                            agent_profile: AgentProfile.find_by!(slug: "backend"),
                            task: "T", state: :running) # was unblocked by an operator

    with_singleton_method(Swarm::TmuxBridge, :spawn_worker, ->(_) { { tmux_session_name: "x", fifo: "/tmp/x" } }) do
      with_singleton_method(Swarm::TmuxBridge, :send_keys, ->(_a, _d, **) { nil }) do
        assert_difference -> { Event.where(action: "swarm_mission_resumed").count }, 1 do
          mission.advance!
        end
      end
    end

    assert_predicate mission.reload, :executing?
    assert_equal "executing", SwarmEvent.where(swarm_mission: mission, kind: "executing").last&.kind
  end

  test "advance! keeps mission :blocked while any assignment is still :blocked" do
    mission = swarm_missions(:alpha); mission.update!(state: :blocked)
    SwarmAssignment.create!(swarm_mission: mission,
                            agent_profile: AgentProfile.find_by!(slug: "backend"),
                            task: "still-blocked", state: :blocked, block_reason: "Need creds")
    SwarmAssignment.create!(swarm_mission: mission,
                            agent_profile: AgentProfile.find_by!(slug: "frontend"),
                            task: "moved-on", state: :running)

    assert_no_difference -> { Event.where(action: "swarm_mission_resumed").count } do
      mission.advance!
    end

    assert_predicate mission.reload, :blocked?
  end

  test ".advance_all_active fans out one per-mission advance job for every active mission" do
    m1 = swarm_missions(:alpha);          m1.update!(state: :executing)
    swarm_missions(:alpha_cancelled)      # terminal, filtered by .active

    assert_enqueued_with(job: Swarm::AdvanceMissionJob, args: [ m1 ]) do
      SwarmMission.advance_all_active
    end
  end

  test ".advance_all_active does not enqueue advances for terminal missions" do
    swarm_missions(:alpha).update!(state: :failed)
    swarm_missions(:alpha_cancelled)

    assert_no_enqueued_jobs only: Swarm::AdvanceMissionJob do
      SwarmMission.advance_all_active
    end
  end

  test "advance_later enqueues Swarm::AdvanceMissionJob for the mission" do
    mission = swarm_missions(:alpha); mission.update!(state: :executing)
    assert_enqueued_with(job: Swarm::AdvanceMissionJob, args: [ mission ]) do
      mission.advance_later
    end
  end

  test "advance! is idempotent under a concurrent-style double advance (re-checks terminal state in lock)" do
    mission = swarm_missions(:alpha); mission.update!(state: :executing)
    SwarmAssignment.create!(swarm_mission: mission,
                            agent_profile: AgentProfile.find_by!(slug: "backend"),
                            task: "T", state: :completed)

    with_singleton_method(Swarm::TmuxBridge, :close_worker, ->(_a) { nil }) do
      mission.advance!
      # Second advance simulates an overlapping orchestrator tick landing
      # after the first already resolved the mission. It must be a no-op and
      # must not emit a duplicate "completed" SwarmEvent.
      SwarmMission.find(mission.id).advance!
    end

    assert_predicate mission.reload, :complete?
    assert_equal 1, SwarmEvent.where(swarm_mission: mission, kind: "completed").count
    assert_equal 1, mission.events.where(action: "swarm_mission_completed").count
  end
end
