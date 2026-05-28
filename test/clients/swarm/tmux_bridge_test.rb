require "test_helper"
require "support/method_stub"

class Swarm::TmuxBridgeTest < ActiveSupport::TestCase
  setup do
    Current.user = users(:one)
    @assignment = SwarmAssignment.create!(
      swarm_mission: swarm_missions(:alpha),
      agent_profile: agent_profiles(:backend),
      task: "Do the thing"
    )
  end

  test "spawn_worker forwards the mission's effective working directory + profile metadata" do
    captured = nil
    assignment = @assignment
    with_singleton_method(AgentsSupervisor::Client, :call, ->(method, params = {}, **) {
      captured = [ method, params ]
      { "tmux_session_name" => "mop-swarm-#{assignment.id}", "fifo" => "/tmp/x.fifo" }
    }) do
      Swarm::TmuxBridge.spawn_worker(@assignment)
    end

    assert_equal "swarm.spawn_worker", captured[0]
    params = captured[1]
    assert_equal @assignment.id, params[:assignment_id]
    assert_equal "backend",      params[:profile_slug]
    assert_equal 120,            params[:cols]
    assert_equal 40,             params[:rows]
    assert_equal @assignment.swarm_mission.effective_working_directory, params[:cwd]
  end

  test "spawn_worker forwards explicit mission working_directory when set" do
    @assignment.swarm_mission.update!(working_directory: Rails.root.join("storage/workspace").to_s)
    captured = nil
    assignment = @assignment
    with_singleton_method(AgentsSupervisor::Client, :call, ->(method, params = {}, **) {
      captured = [ method, params ]
      { "tmux_session_name" => "mop-swarm-#{assignment.id}", "fifo" => "/tmp/x.fifo" }
    }) do
      Swarm::TmuxBridge.spawn_worker(@assignment)
    end
    assert_equal Rails.root.join("storage/workspace").to_s, captured[1][:cwd]
  end

  test "send_keys forwards to swarm.send_keys with submit: false by default" do
    captured = nil
    with_singleton_method(AgentsSupervisor::Client, :call, ->(method, params = {}, **) {
      captured = [ method, params ]
      { "ok" => true }
    }) do
      Swarm::TmuxBridge.send_keys(@assignment, "yes\n")
    end
    assert_equal [ "swarm.send_keys", { assignment_id: @assignment.id, data: "yes\n", submit: false } ], captured
  end

  test "send_keys forwards submit: true so the supervisor adds a discrete Enter keystroke" do
    captured = nil
    with_singleton_method(AgentsSupervisor::Client, :call, ->(method, params = {}, **) {
      captured = [ method, params ]
      { "ok" => true }
    }) do
      Swarm::TmuxBridge.send_keys(@assignment, "kickoff prompt", submit: true)
    end
    assert_equal [ "swarm.send_keys", { assignment_id: @assignment.id, data: "kickoff prompt", submit: true } ], captured
  end

  test "ensure_pipe forwards to swarm.ensure_pipe" do
    captured = nil
    with_singleton_method(AgentsSupervisor::Client, :call, ->(method, params = {}, **) {
      captured = [ method, params ]
      { "ok" => true }
    }) do
      Swarm::TmuxBridge.ensure_pipe(@assignment)
    end
    assert_equal [ "swarm.ensure_pipe", { assignment_id: @assignment.id } ], captured
  end

  test "capture forwards to swarm.capture and returns the pane text" do
    captured = nil
    with_singleton_method(AgentsSupervisor::Client, :call, ->(method, params = {}, **) {
      captured = [ method, params ]
      { "text" => "pane scrollback content" }
    }) do
      result = Swarm::TmuxBridge.capture(@assignment)
      assert_equal "pane scrollback content", result
    end
    assert_equal [ "swarm.capture", { assignment_id: @assignment.id, lines: 5000 } ], captured
  end

  test "close_worker forwards to swarm.close_worker" do
    captured = nil
    with_singleton_method(AgentsSupervisor::Client, :call, ->(method, params = {}, **) {
      captured = [ method, params ]
      { "ok" => true }
    }) do
      Swarm::TmuxBridge.close_worker(@assignment)
    end
    assert_equal [ "swarm.close_worker", { assignment_id: @assignment.id } ], captured
  end

  test "fifo_path returns tmp/sockets/swarm-<id>.fifo under Rails.root" do
    path = Swarm::TmuxBridge.fifo_path(@assignment)
    assert_equal Rails.root.join("tmp/sockets/swarm-#{@assignment.id}.fifo").to_s, path.to_s
  end
end
