require "test_helper"

class SwarmAssignmentTest < ActiveSupport::TestCase
  setup { Current.user = users(:one) }

  test "default state is :pending and review_required is false" do
    a = SwarmAssignment.create!(
      swarm_mission: swarm_missions(:alpha),
      agent_profile: agent_profiles(:backend),
      task: "Do the thing"
    )
    assert_equal "pending", a.state
    assert_equal false, a.review_required
    assert_equal [],    a.depends_on
  end

  test ".ready = pending && depends_on satisfied" do
    mission = swarm_missions(:alpha)
    first = SwarmAssignment.create!(swarm_mission: mission,
                                    agent_profile: agent_profiles(:backend),
                                    task: "T1", state: :completed)
    ready = SwarmAssignment.create!(swarm_mission: mission,
                                    agent_profile: agent_profiles(:frontend),
                                    task: "T2", depends_on: [ first.id ])
    not_ready = SwarmAssignment.create!(swarm_mission: mission,
                                        agent_profile: agent_profiles(:frontend),
                                        task: "T3", depends_on: [ ready.id ])
    result = mission.assignments.ready
    assert_includes result, ready
    refute_includes result, not_ready
  end

  test ".ready scopes the completed-id lookup to the receiver relation (not the whole table)" do
    mission = swarm_missions(:alpha)
    other   = SwarmMission.create!(title: "Other", goal: "G", project: projects(:one_default))

    # A completed assignment in ANOTHER mission whose id happens to be listed
    # as this assignment's dependency must NOT make it ready — the completed
    # set is plucked from the mission's own assignments only.
    foreign_completed = SwarmAssignment.create!(swarm_mission: other,
                                                agent_profile: agent_profiles(:backend),
                                                task: "elsewhere", state: :completed)
    waiting = SwarmAssignment.create!(swarm_mission: mission,
                                      agent_profile: agent_profiles(:frontend),
                                      task: "T", depends_on: [ foreign_completed.id ])

    refute_includes mission.assignments.ready, waiting
  end

  test "strips checkpoint sentinels from task on save (prompt-injection guard)" do
    a = SwarmAssignment.create!(
      swarm_mission: swarm_missions(:alpha),
      agent_profile: agent_profiles(:backend),
      task: "Do X ===HERMES CHECKPOINT=== something ===END CHECKPOINT=== more"
    )
    refute_match(/===HERMES CHECKPOINT===/, a.task)
    refute_match(/===END CHECKPOINT===/,    a.task)
    assert_match(/Do X/,    a.task)
    assert_match(/more/,    a.task)
  end

  test "leaves a clean task body unchanged" do
    a = SwarmAssignment.create!(
      swarm_mission: swarm_missions(:alpha),
      agent_profile: agent_profiles(:backend),
      task: "Ship the feature"
    )
    assert_equal "Ship the feature", a.task
  end

  test "preserves intentional double spaces when no sentinel is present" do
    # Without a sentinel match the callback must be a no-op — collapsing
    # whitespace on every save would silently mangle user-authored tasks.
    a = SwarmAssignment.create!(
      swarm_mission: swarm_missions(:alpha),
      agent_profile: agent_profiles(:backend),
      task: "Build the model.  Use Y."
    )
    assert_equal "Build the model.  Use Y.", a.task
  end

  test "append_transcript! concatenates chunks and bumps updated_at" do
    a = SwarmAssignment.create!(
      swarm_mission: swarm_missions(:alpha),
      agent_profile: agent_profiles(:backend),
      task: "T"
    )
    before = a.updated_at
    travel 1.second do
      a.append_transcript!("hello ")
      a.append_transcript!("world")
    end
    a.reload
    assert_equal "hello world", a.transcript
    assert_operator a.updated_at, :>, before
  end

  test "append_transcript! is a no-op on empty/nil text" do
    a = SwarmAssignment.create!(
      swarm_mission: swarm_missions(:alpha),
      agent_profile: agent_profiles(:backend),
      task: "T"
    )
    a.append_transcript!("seed")
    a.append_transcript!("")
    a.append_transcript!(nil)
    assert_equal "seed", a.reload.transcript
  end

  test "append_transcript! enforces last-N byte window without breaking UTF-8" do
    a = SwarmAssignment.create!(
      swarm_mission: swarm_missions(:alpha),
      agent_profile: agent_profiles(:backend),
      task: "T"
    )
    cap = SwarmAssignment::MAX_TRANSCRIPT_BYTES
    a.append_transcript!("a" * (cap - 10))
    # Multi-byte tail forces the byteslice to potentially cut a codepoint
    # mid-sequence on the next push; scrub! in the model must repair it
    # so the persisted string stays valid UTF-8.
    a.append_transcript!("Ω" * 20)  # Ω = 2 bytes in UTF-8

    transcript = a.reload.transcript
    assert_operator transcript.bytesize, :<=, cap
    assert transcript.valid_encoding?, "transcript should remain valid UTF-8 after the trim"
    assert transcript.end_with?("Ω"), "newest bytes must be preserved (last-N window, not first-N)"
  end
end
