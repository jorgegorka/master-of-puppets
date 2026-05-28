require "test_helper"
require_relative "concerns/cross_tenancy_assertions"

class SwarmMissionsControllerTest < ActionDispatch::IntegrationTest
  include CrossTenancyAssertions

  setup do
    Current.user = users(:one)
    AgentProfile.refresh_from_yaml!
    sign_in_as users(:one)
  end

  test "create kicks off decompose_later + redirects to show" do
    assert_enqueued_with(job: Swarm::DecompositionJob) do
      post swarm_missions_path,
           params: { swarm_mission: { title: "M", goal: "Build the X", mode: "auto" } }
    end
    mission = SwarmMission.order(:id).last
    assert_redirected_to swarm_mission_path(mission)
    assert_equal users(:one), mission.user,       "user default should fire from Current.user"
    assert_equal users(:one), mission.created_by, "created_by default should fire from Current.user"
  end

  test "create stores working_directory when provided" do
    post swarm_missions_path,
         params: { swarm_mission: { title: "M", goal: "G", mode: "auto",
                                    working_directory: Rails.root.join("storage/workspace").to_s } }
    mission = SwarmMission.order(:id).last
    assert_equal Rails.root.join("storage/workspace").to_s, mission.working_directory
  end

  test "create re-renders new when working_directory is invalid" do
    post swarm_missions_path,
         params: { swarm_mission: { title: "M", goal: "G", mode: "auto",
                                    working_directory: "tmp/relative" } }
    assert_response :unprocessable_entity
  end

  test "show returns 404 for missions owned by another user" do
    # users(:two) added in Task 6.0 Step 4 specifically for cross-tenancy tests.
    mission = SwarmMission.create!(user: users(:two), created_by: users(:two), title: "X", goal: "Y")
    assert_404_for_cross_tenant_show swarm_mission_path(mission)
  end

  test "update returns 404 for missions owned by another user" do
    foreign = SwarmMission.create!(user: users(:two), created_by: users(:two),
                                   title: "X", goal: "Y")
    patch swarm_mission_path(foreign), params: { swarm_mission: { mode: "manual" } }
    assert_response :not_found
    assert_equal "auto", foreign.reload.mode, "foreign mission state must not change"
  end

  test "destroy returns 404 for missions owned by another user" do
    foreign = SwarmMission.create!(user: users(:two), created_by: users(:two),
                                   title: "X", goal: "Y")
    delete swarm_mission_path(foreign)
    assert_response :not_found
    assert SwarmMission.exists?(foreign.id), "foreign mission must not be destroyed"
  end

  test "assignments#update returns 404 for foreign mission" do
    foreign = SwarmMission.create!(user: users(:two), created_by: users(:two),
                                   title: "X", goal: "Y")
    foreign_asg = SwarmAssignment.create!(swarm_mission: foreign,
                                          agent_profile: agent_profiles(:backend),
                                          task: "Foreign task")
    patch swarm_mission_assignment_path(foreign, foreign_asg),
          params: { state: "cancelled" }
    assert_response :not_found
    assert_equal "pending", foreign_asg.reload.state, "foreign assignment must not change"
  end

  test "cancellations#create returns 404 for foreign mission" do
    foreign = SwarmMission.create!(user: users(:two), created_by: users(:two),
                                   title: "X", goal: "Y", state: :executing)
    post swarm_mission_cancellation_path(foreign), params: { reason: "stop" }
    assert_response :not_found
    refute_predicate foreign.reload, :cancelled?, "foreign mission must not be cancelled"
  end

  test "starts#create returns 404 for foreign mission" do
    foreign = SwarmMission.create!(user: users(:two), created_by: users(:two),
                                   title: "X", goal: "Y", state: :dispatching)
    post swarm_mission_start_path(foreign)
    assert_response :not_found
    assert_equal "dispatching", foreign.reload.state, "foreign mission must not be dispatched"
  end
end
