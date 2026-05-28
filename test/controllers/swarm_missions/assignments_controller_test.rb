require "test_helper"

class SwarmMissions::AssignmentsControllerTest < ActionDispatch::IntegrationTest
  setup do
    Current.user = users(:one)
    sign_in_as users(:one)
    AgentProfile.refresh_from_yaml!
    @mission = swarm_missions(:alpha)
    @mission.update!(state: :executing)
  end

  test "update delegates a cancel transition to the model" do
    asg = SwarmAssignment.create!(swarm_mission: @mission,
                                  agent_profile: AgentProfile.find_by!(slug: "backend"),
                                  task: "T", state: :running)
    with_singleton_method(Swarm::TmuxBridge, :close_worker, ->(_a) { nil }) do
      patch swarm_mission_assignment_path(@mission, asg), params: { state: "cancelled" }
    end
    assert_redirected_to swarm_mission_path(@mission)
    assert_predicate asg.reload, :cancelled?
  end

  test "update delegates an unblock (operator_input) to the model" do
    asg = SwarmAssignment.create!(swarm_mission: @mission,
                                  agent_profile: AgentProfile.find_by!(slug: "backend"),
                                  task: "T", state: :blocked, block_reason: "Need creds")
    sent = nil
    with_singleton_method(Swarm::TmuxBridge, :send_keys, ->(_a, data, **) { sent = data }) do
      patch swarm_mission_assignment_path(@mission, asg),
            params: { operator_input: "here is the info" }
    end
    assert_equal "here is the info", sent
    assert_predicate asg.reload, :running?
  end

  test "update delegates a review_required toggle to the model" do
    asg = SwarmAssignment.create!(swarm_mission: @mission,
                                  agent_profile: AgentProfile.find_by!(slug: "backend"),
                                  task: "T", state: :completed, review_required: true)
    patch swarm_mission_assignment_path(@mission, asg),
          params: { review_required: "false" }
    assert_redirected_to swarm_mission_path(@mission)
    assert_equal false, asg.reload.review_required
  end

  test "update is scoped to the current user's mission" do
    other_mission = SwarmMission.create!(title: "Other", goal: "G",
                                         project: projects(:two_default), user: users(:two))
    asg = SwarmAssignment.create!(swarm_mission: other_mission,
                                  agent_profile: AgentProfile.find_by!(slug: "backend"),
                                  task: "T", state: :running)
    patch swarm_mission_assignment_path(other_mission, asg), params: { state: "cancelled" }
    assert_response :not_found
    assert_equal "running", asg.reload.state
  end
end
