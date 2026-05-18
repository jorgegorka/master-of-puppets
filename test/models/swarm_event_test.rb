require "test_helper"

class SwarmEventTest < ActiveSupport::TestCase
  setup { Current.user = users(:one) }

  test "log! creates a row with occurred_at + sets defaults" do
    mission = swarm_missions(:alpha)
    ev = SwarmEvent.log!(mission: mission, kind: "decomposed", message: "5 assignments planned",
                         data: { assignment_count: 5 })
    assert_equal mission, ev.swarm_mission
    assert_in_delta Time.current.to_f, ev.occurred_at.to_f, 1.0
    assert_equal 5, ev.data["assignment_count"]
  end

  test ".recent orders by occurred_at descending" do
    mission = swarm_missions(:alpha)
    a = SwarmEvent.log!(mission: mission, kind: "k1", message: "first",  data: {}, occurred_at: 5.minutes.ago)
    b = SwarmEvent.log!(mission: mission, kind: "k2", message: "second", data: {})
    assert_equal [ b, a ], mission.swarm_events.recent.to_a.first(2)
  end

  test "prune! deletes old events on completed missions" do
    completed = SwarmMission.create!(user: users(:one), created_by: users(:one),
                                     title: "C", goal: "G", state: :complete)
    old = SwarmEvent.log!(mission: completed, kind: "checkpoint", message: "old",
                          data: {}, occurred_at: 60.days.ago)
    assert_difference -> { SwarmEvent.where(id: old.id).count }, -1 do
      SwarmEvent.prune!
    end
  end

  test "prune! deletes old events on cancelled missions" do
    cancelled = swarm_missions(:alpha_cancelled)
    old = SwarmEvent.log!(mission: cancelled, kind: "checkpoint", message: "old",
                          data: {}, occurred_at: 60.days.ago)
    SwarmEvent.prune!
    refute SwarmEvent.exists?(old.id)
  end

  test "prune! keeps old events on active/planning missions" do
    active = swarm_missions(:alpha) # :planning
    old = SwarmEvent.log!(mission: active, kind: "checkpoint", message: "old",
                          data: {}, occurred_at: 60.days.ago)
    SwarmEvent.prune!
    assert SwarmEvent.exists?(old.id), "active mission's old events must be retained"
  end

  test "prune! keeps recent events on completed missions" do
    completed = SwarmMission.create!(user: users(:one), created_by: users(:one),
                                     title: "C2", goal: "G", state: :complete)
    recent = SwarmEvent.log!(mission: completed, kind: "checkpoint", message: "recent",
                             data: {}, occurred_at: 5.days.ago)
    SwarmEvent.prune!
    assert SwarmEvent.exists?(recent.id), "events newer than retention must be kept"
  end
end
