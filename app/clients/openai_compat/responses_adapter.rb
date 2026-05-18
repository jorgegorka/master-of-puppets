module OpenaiCompat
  # Translates an OpenAI Responses API request body into internal
  # ChatSession + Message records. The records are persisted before
  # `to_internal` returns; the caller is expected to call
  # `Message::Streamable#advance!` on the returned assistant message
  # to produce the actual turn.
  #
  # Multi-turn (`previous_response_id`) is deferred to Phase 7.5 —
  # each /v1/responses request currently creates a fresh ChatSession.
  # `tools` and `max_output_tokens` are likewise ignored for Phase 7:
  # tool surface comes from the user's internal/MCP/skill enablements,
  # not the request body.
  module ResponsesAdapter
    InvalidRequestError = Class.new(StandardError)

    # Provider inference is best-effort. The mapping is intentionally
    # narrow — we'd rather fall through to the safe default than mis-route
    # a request to the wrong provider's API key.
    OPENAI_PREFIXES    = %w[gpt- chatgpt- o1- o3- o4-].freeze
    ANTHROPIC_PREFIXES = %w[claude-].freeze
    OLLAMA_PREFIXES    = %w[llama mistral codellama qwen gemma phi].freeze

    DEFAULT_PROVIDER = "openai".freeze
    TITLE_LIMIT      = 80

    module_function

    # Returns [chat_session, assistant_message] — both persisted.
    # Raises InvalidRequestError if the request body is malformed.
    #
    # Wrapped in a transaction so a mid-sequence create! failure leaves no
    # orphan ChatSession or Messages. This adapter is the public entry point
    # for externally-driven /v1/responses calls — partial failures must be
    # invisible to the caller.
    def to_internal(params, user:)
      model    = coerce_model!(params)
      provider = infer_provider(model)
      input    = coerce_input!(params)

      if params[:tools].present? || params["tools"].present?
        Rails.logger.warn("[OpenaiCompat::ResponsesAdapter] request `tools` ignored — Phase 7 uses internal+MCP+skill tools only")
      end

      chat_session = nil
      assistant    = nil
      ChatSession.transaction do
        chat_session = ChatSession.create!(
          user:           user,
          title:          synthesized_title(input),
          model:          model,
          provider:       provider,
          last_active_at: Time.current
        )

        maybe_create_system_message(chat_session, params, model:, provider:)
        build_input_messages(chat_session, input, model:, provider:)

        assistant = chat_session.messages.create!(
          role:           :assistant,
          status:         :pending,
          content_blocks: [],
          model:          model,
          provider:       provider
        )
      end

      [ chat_session, assistant ]
    end

    # --- coercion --------------------------------------------------------

    def coerce_model!(params)
      raw = params[:model] || params["model"]
      raise InvalidRequestError, "model must be a non-empty string" unless raw.is_a?(String)

      stripped = raw.strip
      raise InvalidRequestError, "model must be a non-empty string" if stripped.empty?

      stripped
    end

    def coerce_input!(params)
      input = params.key?(:input) ? params[:input] : params["input"]
      case input
      when String, Array then input
      else
        raise InvalidRequestError, "input must be a string or array of message items"
      end
    end

    def infer_provider(model)
      return "openai"    if OPENAI_PREFIXES.any?    { |p| model.start_with?(p) }
      return "anthropic" if ANTHROPIC_PREFIXES.any? { |p| model.start_with?(p) }
      return "ollama"    if OLLAMA_PREFIXES.any?    { |p| model.start_with?(p) } || model.include?(":")

      DEFAULT_PROVIDER
    end

    # --- title -----------------------------------------------------------

    def synthesized_title(input)
      first = first_text_for_title(input)
      (first.presence || "API request").to_s.first(TITLE_LIMIT)
    end

    def first_text_for_title(input)
      case input
      when String then input
      when Array  then extract_first_array_text(input)
      end
    end

    def extract_first_array_text(items)
      items.each do |item|
        next unless item.is_a?(Hash)
        next unless message_item?(item)

        text = collect_text(item["content"] || item[:content])
        return text unless text.empty?
      end
      nil
    end

    # --- message creation ------------------------------------------------

    def maybe_create_system_message(chat_session, params, model:, provider:)
      instructions = (params[:instructions] || params["instructions"]).to_s
      return if instructions.empty?

      chat_session.messages.create!(
        role:           :system,
        status:         :completed,
        content_blocks: [ { "type" => "text", "text" => instructions } ],
        model:          model,
        provider:       provider
      )
    end

    def build_input_messages(chat_session, input, model:, provider:)
      case input
      when String
        create_message(chat_session, role: :user, text: input, model:, provider:)
      when Array
        input.each do |item|
          next unless item.is_a?(Hash) && message_item?(item)

          role = (item["role"] || item[:role]).to_s
          # System-role items in the input array are silently skipped —
          # `instructions` is the canonical source of the system message.
          # Accepting both here would produce duplicate system messages.
          next unless %w[user assistant].include?(role)

          text = collect_text(item["content"] || item[:content])
          create_message(chat_session, role: role.to_sym, text: text, model:, provider:)
        end
      end
    end

    def create_message(chat_session, role:, text:, model:, provider:)
      chat_session.messages.create!(
        role:           role,
        status:         :completed,
        content_blocks: [ { "type" => "text", "text" => text } ],
        model:          model,
        provider:       provider
      )
    end

    # --- helpers ---------------------------------------------------------

    def message_item?(item)
      (item["type"] || item[:type]).to_s == "message"
    end

    # Flattens a content array into a single string. OpenAI Responses uses
    # `input_text` for user blocks and `output_text` for assistant blocks;
    # plain `text` is accepted too for permissiveness.
    def collect_text(content)
      Array(content).filter_map do |block|
        next block if block.is_a?(String)
        next unless block.is_a?(Hash)

        type = (block["type"] || block[:type]).to_s
        next unless %w[input_text output_text text].include?(type)

        (block["text"] || block[:text]).to_s
      end.join
    end
  end
end
