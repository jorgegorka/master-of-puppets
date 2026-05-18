require "test_helper"

class SwarmMission::DecompositionPromptTest < ActiveSupport::TestCase
  setup { Current.user = users(:one) }

  test "renders mission goal + profile list + skill list" do
    mission  = swarm_missions(:alpha)
    profiles = AgentProfile.rostered.to_a
    rendered = mission.decomposition_prompt(profiles: profiles, user: users(:one)).to_s

    assert_match(/Build the X feature/, rendered)
    assert_match(/Backend Worker/, rendered)
    assert_match(/Frontend Worker/, rendered)
    assert_match(/Return JSON with the following shape/, rendered)
  end

  test "is safe with zero rostered profiles" do
    assert_nothing_raised do
      swarm_missions(:alpha).decomposition_prompt(profiles: [], user: users(:one)).to_s
    end
  end

  test "normal-sized prompts are not truncated" do
    mission  = swarm_missions(:alpha)
    profiles = AgentProfile.rostered.to_a
    rendered = mission.decomposition_prompt(profiles: profiles, user: users(:one)).to_s

    assert rendered.bytesize <= SwarmMission::DecompositionPrompt::MAX_PROMPT_BYTES
    refute_match(/truncated to fit prompt budget/, rendered)
  end

  test "oversized prompts are capped at MAX_PROMPT_BYTES with a truncation marker" do
    huge   = SwarmMission.new(title: "X", goal: "Z" * 20_000)
    prompt = SwarmMission::DecompositionPrompt.new(mission: huge, profiles: [], user: users(:one))

    rendered = prompt.to_s
    assert_operator rendered.bytesize, :<=, SwarmMission::DecompositionPrompt::MAX_PROMPT_BYTES
    assert_match(/truncated to fit prompt budget/, rendered)
  end
end
