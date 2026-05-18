class SwarmMission::DecompositionPrompt
  TEMPLATE_PATH = Rails.root.join("app/models/swarm_mission/decomposition_prompt.erb")

  # Cap rendered prompt size. With ~8 profiles × ~20 enabled skills each
  # the listing can balloon past sensible limits — we post-process and
  # truncate rather than touching the ERB so the structure stays readable.
  MAX_PROMPT_BYTES   = 16 * 1024
  TRUNCATION_MARKER  = "\n\n…[truncated to fit prompt budget]"

  attr_reader :mission, :profiles, :user

  def initialize(mission:, profiles:, user:)
    @mission, @profiles, @user = mission, profiles, user
  end

  def to_s
    rendered = ERB.new(TEMPLATE_PATH.read, trim_mode: "-").result(binding)
    return rendered if rendered.bytesize <= MAX_PROMPT_BYTES

    budget = MAX_PROMPT_BYTES - TRUNCATION_MARKER.bytesize
    rendered.byteslice(0, budget).to_s + TRUNCATION_MARKER
  end
end
