module OpenaiCompat
  # Translates an OpenAI Chat Completions API request body
  # (`POST /v1/chat/completions`) into internal ChatSession + Message records.
  #
  # Unlike the Responses API (which uses `input` + `instructions`), the legacy
  # chat-completions shape carries the full turn-by-turn history in a
  # `messages: [...]` array of `{role:, content:}` pairs. Multiple `role:
  # "system"` entries are concatenated with `\n\n` (H12 hardening item — OpenAI
  # itself accepts this and many client libraries — e.g. langchain — rely on
  # being able to layer a "behavior" system prompt on top of a "persona" one).
  #
  # Same contract as `ResponsesAdapter#to_internal`: returns
  # [chat_session, assistant_message], both persisted, with the assistant
  # message in `:pending` state ready for `Message::Streamable#advance!`.
  module ChatCompletionsAdapter
    InvalidRequestError = Class.new(StandardError)

    TITLE_LIMIT       = 80
    HISTORY_ROLES     = %w[user assistant].freeze

    module_function

    # Returns [chat_session, assistant_message] — both persisted.
    # Raises InvalidRequestError if the request body is malformed.
    #
    # Wrapped in a transaction so a mid-sequence create! failure leaves no
    # orphan ChatSession or Messages.
    def to_internal(params, user:)
      model    = coerce_model!(params)
      provider = ModelInference.infer_provider(model)
      messages = coerce_messages!(params)

      if params[:tools].present? || params["tools"].present?
        Rails.logger.warn("[OpenaiCompat::ChatCompletionsAdapter] request `tools` ignored — Phase 7 uses internal+MCP+skill tools only")
      end

      system_text, history = partition_messages(messages)

      chat_session = nil
      assistant    = nil
      ChatSession.transaction do
        chat_session = ChatSession.create!(
          user:           user,
          title:          synthesized_title(history),
          model:          model,
          provider:       provider,
          last_active_at: Time.current
        )

        maybe_create_system_message(chat_session, system_text, model: model, provider: provider)
        build_history_messages(chat_session, history, model: model, provider: provider)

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

    def coerce_messages!(params)
      messages = params[:messages] || params["messages"]
      unless messages.is_a?(Array) && messages.any?
        raise InvalidRequestError, "messages must be a non-empty array"
      end

      messages
    end

    # --- partition / system concatenation --------------------------------

    # Splits the messages array into:
    #   * a single concatenated system string (joined with "\n\n") — empty if
    #     no system messages were present
    #   * the remaining non-system messages in their original order
    #
    # OpenAI accepts multiple `role: "system"` entries (and clients like
    # langchain layer them); concatenating with a paragraph break is the
    # canonical reduction.
    def partition_messages(messages)
      system_parts = []
      history      = []

      messages.each do |m|
        next unless m.is_a?(Hash) || m.respond_to?(:to_h)

        role    = (m[:role] || m["role"]).to_s
        content = extract_text(m[:content] || m["content"])

        if role == "system"
          system_parts << content unless content.empty?
        else
          history << m
        end
      end

      [ system_parts.join("\n\n"), history ]
    end

    # Chat-completions `content` is usually a String, but newer multimodal
    # variants ship an array of `{type: "text", text: "..."}` blocks too. We
    # accept both — anything we can't map to text is silently dropped.
    def extract_text(content)
      case content
      when String then content
      when Array
        content.filter_map do |block|
          next block if block.is_a?(String)
          next unless block.is_a?(Hash)

          type = (block["type"] || block[:type]).to_s
          next unless %w[text input_text output_text].include?(type)

          (block["text"] || block[:text]).to_s
        end.join
      when nil then ""
      else content.to_s
      end
    end

    # --- title -----------------------------------------------------------

    def synthesized_title(history)
      first_user = history.find { |m| (m[:role] || m["role"]).to_s == "user" }
      text = first_user ? extract_text(first_user[:content] || first_user["content"]) : nil
      (text.presence || "API request").to_s.first(TITLE_LIMIT)
    end

    # --- message creation ------------------------------------------------

    def maybe_create_system_message(chat_session, system_text, model:, provider:)
      return if system_text.blank?

      chat_session.messages.create!(
        role:           :system,
        status:         :completed,
        content_blocks: [ { "type" => "text", "text" => system_text } ],
        model:          model,
        provider:       provider
      )
    end

    def build_history_messages(chat_session, history, model:, provider:)
      history.each do |m|
        role = (m[:role] || m["role"]).to_s

        if role == "tool"
          Rails.logger.warn("[OpenaiCompat::ChatCompletionsAdapter] role:tool history items dropped — tool-call replay lands in Phase 7.5")
          next
        end

        next unless HISTORY_ROLES.include?(role)

        text       = extract_text(m[:content] || m["content"])
        tool_calls = m[:tool_calls] || m["tool_calls"]

        if role == "assistant" && tool_calls.present?
          if text.blank?
            Rails.logger.warn("[OpenaiCompat::ChatCompletionsAdapter] assistant tool_calls history items dropped — tool-call replay lands in Phase 7.5")
            next
          else
            Rails.logger.warn("[OpenaiCompat::ChatCompletionsAdapter] assistant tool_calls stripped from history — tool-call replay lands in Phase 7.5")
          end
        end

        chat_session.messages.create!(
          role:           role.to_sym,
          status:         :completed,
          content_blocks: [ { "type" => "text", "text" => text } ],
          model:          model,
          provider:       provider
        )
      end
    end
  end
end
