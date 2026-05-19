module OpenaiCompat
  # Translates internal `Message::Streamable` stream events into OpenAI
  # Chat-Completions SSE chunks. Chat-completions SSE differs from the
  # Responses-API format in two important ways:
  #
  #   * No named events — chunks are framed as `data: <json>\n\n` only.
  #     (Responses uses `event: <type>\ndata: <json>\n\n`.)
  #   * Single envelope shape: every chunk is a `chat.completion.chunk`
  #     carrying a `choices[]` delta. The terminal frame has
  #     `finish_reason: "stop"`; a separate trailing frame ships `usage`.
  #
  # The stream terminates with the literal sentinel `data: [DONE]\n\n` written
  # by the controller (not the translator).
  #
  # Tool-call frames (`tool_calls` deltas, `finish_reason: "tool_calls"`) are
  # deferred to Phase 7.5 — the minimum-viable surface for Cursor / Continue /
  # langchain is text-only.
  module ChatCompletionsTranslator
    # Per-stream state carried across translate() calls.
    #
    #   * `id`          — assigned on `:message_start`, reused across all chunks
    #   * `model`       — captured on `:message_start` (or from the assistant
    #                     row when streaming was never started)
    #   * `created_at`  — Unix epoch seconds, frozen at first translate so all
    #                     chunks ship the same `created` timestamp
    #   * `role_sent`   — flag: true once the first chunk (the `delta:
    #                     {role: "assistant"}` opener) has been emitted, so
    #                     subsequent text-deltas don't repeat the role
    #   * `assistant_message` — used by `completed_frames` / `full_response`
    #                           to read usage off the DB row post-finalize
    Context = Struct.new(:id, :model, :created_at, :assistant_message, :role_sent, keyword_init: true) do
      def initialize(**kw)
        super
        self.created_at ||= Time.current.to_i
        self.role_sent = false if role_sent.nil?
      end
    end

    module_function

    # Returns an Array of chunk Hashes — each one a complete
    # `chat.completion.chunk` envelope. Each chunk is the JSON payload of
    # one `data:` SSE line; the controller is responsible for the framing.
    # Returns `[]` for unhandled event types so the caller can `.each` blindly.
    # NEVER raises.
    def translate(event, ctx)
      case event[:type]
      when :message_start
        ctx.id    = "chatcmpl-#{SecureRandom.hex(12)}"
        ctx.model = event[:model] || ctx.model
        # No chunk yet — the opening `delta: {role: "assistant"}` chunk fires
        # on the FIRST text-delta. OpenAI behaves the same way: the role
        # opener and the first content slice arrive together on the wire.
        []
      when :text_delta
        emit_text_delta(event, ctx)
      else
        []
      end
    end

    # Called by the controller AFTER `advance!` returns and `finalize!` has
    # persisted prompt/completion token counts on the assistant message. Two
    # chunks: the terminal finish-reason chunk and the usage chunk. The wire
    # `data: [DONE]\n\n` sentinel is written by the controller afterwards.
    def completed_frames(ctx)
      msg = reload_assistant(ctx)

      # OpenAI's documented finish_reason set is
      # `stop | length | tool_calls | content_filter | function_call` — no
      # "error". Runtime errors surface via the streamable rescue path / HTTP
      # status, not by inventing a non-spec finish_reason.
      finish = base_chunk(ctx).merge(
        choices: [ { index: 0, delta: {}, finish_reason: "stop" } ]
      )
      usage = base_chunk(ctx).merge(
        choices: [],
        usage:   usage_payload(msg)
      )

      [ finish, usage ]
    end

    # Non-streaming full-response envelope (`stream: false`).
    def full_response(ctx)
      msg  = reload_assistant(ctx)
      text = Array(msg&.content_blocks).filter_map do |b|
        b["text"].to_s if b.is_a?(Hash) && b["type"] == "text"
      end.join

      {
        id:      ctx.id || "chatcmpl-#{SecureRandom.hex(12)}",
        object:  "chat.completion",
        created: ctx.created_at,
        model:   ctx.model || msg&.model,
        choices: [ {
          index:         0,
          message:       { role: "assistant", content: text },
          finish_reason: "stop"
        } ],
        usage:   usage_payload(msg)
      }
    end

    # --- chunk builders ----------------------------------------------------

    def emit_text_delta(event, ctx)
      frames = []
      unless ctx.role_sent
        frames << base_chunk(ctx).merge(
          choices: [ { index: 0, delta: { role: "assistant", content: "" }, finish_reason: nil } ]
        )
        ctx.role_sent = true
      end

      frames << base_chunk(ctx).merge(
        choices: [ { index: 0, delta: { content: event[:text].to_s }, finish_reason: nil } ]
      )
      frames
    end

    def base_chunk(ctx)
      {
        id:      ctx.id,
        object:  "chat.completion.chunk",
        created: ctx.created_at,
        model:   ctx.model
      }
    end

    # Reload the assistant message so we read post-`finalize!` token counts.
    # `advance!`'s stream loop doesn't write usage until AFTER its yield loop
    # exits; the cached row would otherwise still hold zeros.
    def reload_assistant(ctx)
      msg = ctx.assistant_message
      return nil unless msg

      msg.respond_to?(:reload) ? msg.reload : msg
    end

    def usage_payload(msg)
      input  = msg&.prompt_tokens.to_i
      output = msg&.completion_tokens.to_i
      {
        prompt_tokens:     input,
        completion_tokens: output,
        total_tokens:      input + output
      }
    end
  end
end
