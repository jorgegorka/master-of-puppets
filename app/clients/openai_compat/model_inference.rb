module OpenaiCompat
  # Shared provider-inference heuristic for the OpenAI-compatible API surface.
  # Both `ResponsesAdapter` and `ChatCompletionsAdapter` route a request to one
  # of our backing providers based purely on the model name — extracted here so
  # the two adapters can't drift apart.
  #
  # The mapping is intentionally narrow. When in doubt we fall through to the
  # OpenAI default rather than mis-routing a request to the wrong provider's
  # API key (which would surface as a cryptic 401 from the wrong vendor).
  module ModelInference
    OPENAI_PREFIXES    = %w[gpt- chatgpt- o1- o3- o4-].freeze
    ANTHROPIC_PREFIXES = %w[claude-].freeze
    OLLAMA_PREFIXES    = %w[llama mistral codellama qwen gemma phi].freeze

    DEFAULT_PROVIDER = "openai".freeze

    module_function

    def infer_provider(model)
      # OpenAI fine-tunes carry an "ft:" prefix and embed colons
      # (e.g. "ft:gpt-4o-2024-08-06:my-org::abc123"). Strip the ft: wrapper and
      # match the base model so they don't get mis-routed to Ollama by the
      # colon heuristic below.
      base = model.start_with?("ft:") ? model.sub(/\Aft:/, "") : model

      return "openai"    if OPENAI_PREFIXES.any?    { |p| base.start_with?(p) }
      return "anthropic" if ANTHROPIC_PREFIXES.any? { |p| base.start_with?(p) }
      # The colon heuristic (Ollama tags like "llama3:8b") must run *after* the
      # OpenAI/Anthropic prefix checks so colon-bearing OpenAI fine-tunes win.
      return "ollama"    if OLLAMA_PREFIXES.any?    { |p| base.start_with?(p) } || model.include?(":")

      DEFAULT_PROVIDER
    end
  end
end
