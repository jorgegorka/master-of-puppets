require "test_helper"

class EventableTest < ActiveSupport::TestCase
  setup do
    @session = chat_sessions(:one)
  end

  test "track_event records Current.user as creator when set" do
    Current.user = users(:one)
    event = @session.track_event(:archived)
    assert_equal users(:one), event.creator
  end

  test "track_event falls back to the eventable's owner when Current.user is nil (job context)" do
    # Background jobs (AdvanceJob / RunnerJob / OrchestratorLoopJob) run with no
    # Current.user. Without the fallback the audit row would land with a NULL
    # creator_id; the eventable's owning user keeps audit integrity intact.
    Current.user = nil
    event = @session.track_event(:archived)
    assert_equal @session.user, event.creator
    refute_nil event.creator_id, "audit row must not have a NULL creator in job context"
  end

  test "an explicit creator: argument overrides both Current.user and the owner fallback" do
    Current.user = users(:one)
    event = @session.track_event(:archived, creator: users(:two))
    assert_equal users(:two), event.creator
  end

  test "track_event leaves creator nil for a user-less eventable when Current.user is nil" do
    # Global Skills have no owning user; try(:user) returns nil rather than
    # raising, so the audit row is allowed to keep a nil creator.
    Current.user = nil
    skill = skills(:filesystem)
    refute_respond_to skill, :user
    event = skill.track_event(:reloaded)
    assert_nil event.creator
  end
end
