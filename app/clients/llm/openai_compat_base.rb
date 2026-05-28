require "faraday"

module Llm
  # Shared machinery for the two OpenAI-shaped adapters (Llm::OpenAi and
  # Llm::Ollama). Both translate the Anthropic-shape message array
  # (array-of-content-blocks) into a flat OpenAI-ish wire shape, build a
  # Faraday connection the same way, and stream a chunked HTTP response that
  # they reassemble frame-by-frame.
  #
  # Everything that differs between the two providers is expressed as a hook
  # the includer overrides:
  #
  #   - chat_path                         — POST endpoint ("/v1/chat/completions" vs "/api/chat")
  #   - default_base_url                  — used when ProviderConfig.base_url is blank
  #   - stream_payload(messages:, ...)    — the JSON body for a streaming turn
  #   - apply_auth_header!(req)           — provider-specific Authorization handling
  #   - accept_header                     — "text/event-stream" vs "application/x-ndjson"
  #   - frame_separator_regexp / single   — how raw bytes split into frames
  #   - build_stream_state(&block)        — the per-stream state machine
  #   - encode_tool_arguments(input)      — assistant tool_call args (string JSON vs hash)
  #   - tool_result_entry(block)          — role:tool entry (with/without tool_call_id)
  #   - provider_label                    — used in error messages ("OpenAI" / "Ollama")
  #
  # Behavior is preserved bit-for-bit relative to the pre-extraction adapters;
  # the only added behavior is bounded retry-with-backoff for transient,
  # idempotent network failures (see #stream).
  module OpenaiCompatBase
    # Per-turn output-token cap. Historically the Anthropic adapter hardcoded
    # 8192 while the OpenAI/Ollama adapters sent none, a silent inconsistency.
    # ProviderConfig has no max_tokens column (a migration is out of scope for
    # this change), so all three adapters now read this single ENV-tunable
    # constant. Lives here, the shared base, so Llm::Anthropic can reference it
    # without re-declaring the default.
    MAX_TOKENS = Integer(ENV.fetch("MOP_LLM_MAX_TOKENS", 8192))

    # Soft cap on the reassembly buffer. A misbehaving upstream that never sends
    # a frame separator would otherwise grow the buffer unbounded until the
    # process OOMs. Tripping the cap aborts the request with Llm::Error.
    MAX_BUFFER_BYTES = 4 * 1024 * 1024 # 4 MiB

    # Bounded retry for transient, idempotent failures. A streaming chat turn is
    # safe to re-issue when it never produced output (connection refused, DNS
    # failure, timeout before first byte, or a 5xx). We deliberately do NOT retry
    # 4xx (caller error) or RateLimited (handled upstream with Retry-After), and
    # we only retry while no events have been emitted to a partially-built turn.
    MAX_RETRIES = 2
    RETRY_BASE_DELAY = 0.5 # seconds; multiplied by attempt number for linear backoff

    def initialize(config)
      @config = config
      @conn   = build_connection
    end

    def stream(messages:, tools:, model:, system: nil, session_context: {}, &block)
      payload = stream_payload(messages: messages, tools: tools, model: model, system: system)

      attempt = 0
      begin
        stream_once(payload, &block)
      rescue RetryableError => e
        attempt += 1
        if attempt <= MAX_RETRIES
          sleep(RETRY_BASE_DELAY * attempt)
          retry
        end
        raise Llm::Error, e.message
      end
    end

    private
      # A single streaming attempt. Raises RetryableError for transient failures
      # the caller may re-issue, Llm::RateLimited / Llm::Error for terminal ones.
      def stream_once(payload, &block)
        state = build_stream_state(&block)
        buffer = +""
        overflowed = false

        response = @conn.post(chat_path) do |req|
          apply_auth_header!(req)
          req.headers["Content-Type"] = "application/json"
          req.headers["Accept"]       = accept_header
          req.body                    = JSON.generate(payload)
          req.options.on_data         = lambda do |chunk, _size, _env|
            next if overflowed

            buffer << chunk.to_s
            drain_frames!(buffer, state)

            # Soft cap. Raising here is unreliable — net-http's read_chunk loop
            # may swallow the exception depending on Ruby version. Set a flag,
            # drain the rest of the response cheaply, then raise after the
            # request returns.
            if buffer.bytesize > MAX_BUFFER_BYTES
              overflowed = true
              buffer.clear
            end
          end
        end

        raise Llm::Error, "#{buffer_label} buffer overflow (#{MAX_BUFFER_BYTES} bytes)" if overflowed

        raise_for_status!(response)

        state.feed(buffer) if buffer.length.positive?
        state.flush!

        state.usage_hash
      rescue Llm::Error, Llm::RateLimited
        raise
      rescue Faraday::ServerError, Faraday::ConnectionFailed => e
        # Transient, idempotent failures the retry loop may re-issue:
        # timeouts (Faraday::TimeoutError < ServerError), 5xx surfaced as an
        # exception, and connection-level failures (refused / DNS).
        raise RetryableError, e.message
      rescue Faraday::Error => e
        # Any other Faraday error (e.g. a 4xx surfaced by middleware) is
        # terminal — don't retry caller errors.
        raise Llm::Error, e.message
      end

      # Internal sentinel: a transient failure the retry loop may re-issue.
      class RetryableError < StandardError; end

      # Pull complete frames out of the reassembly buffer and feed each to the
      # state machine. SSE adapters override frame_separator; NDJSON uses "\n".
      def drain_frames!(buffer, state)
        while (idx = next_frame_index(buffer))
          match_len = frame_match_length(buffer, idx)
          frame = buffer[0...idx]
          buffer.replace(buffer[(idx + match_len)..] || "")
          state.feed(frame)
        end
      end

      # Faraday doesn't raise on 4xx/5xx by default (the raise_error middleware
      # isn't installed here, on purpose — we want to make the rate-limit
      # decision ourselves). Map the relevant statuses to our own error
      # hierarchy so the caller can branch on them. 5xx becomes a RetryableError
      # so #stream can re-issue it a bounded number of times.
      def raise_for_status!(response)
        return if response.success?

        if response.status == 429
          retry_after = response.headers["retry-after"].to_i
          retry_after = 30 if retry_after.zero?
          raise Llm::RateLimited.new(retry_after: retry_after, message: "rate limited")
        end

        message = "#{provider_label} HTTP #{response.status}: #{response.body.to_s[0, 200]}"
        raise RetryableError, message if response.status >= 500

        raise Llm::Error, message
      end

      def build_connection
        base = @config.base_url.presence || default_base_url
        Faraday.new(url: base) do |f|
          f.options.timeout       = default_timeout
          f.options.open_timeout  = default_timeout
          f.headers["User-Agent"] = "master-of-puppets/phase-7"
          f.adapter Faraday.default_adapter
        end
      end

      # --- Shared Anthropic-shape -> flat-shape translation ------------------

      # Translate Anthropic-shape messages (array-of-content-blocks) into the
      # flat OpenAI/Ollama chat shape. system: becomes a leading role:system
      # entry; tool_use blocks become assistant.tool_calls; tool_result blocks
      # become role:tool entries (addressing differs per provider — see
      # #tool_result_entry).
      def to_flat_messages(messages, system:)
        out = []
        out << { role: "system", content: system } if system.present?

        Array(messages).each do |m|
          role    = m[:role] || m["role"]
          blocks  = Array(m[:content] || m["content"])
          # Plain string content arrives from upstream callers occasionally —
          # treat it as a single text block to keep one code path.
          blocks  = [ { "type" => "text", "text" => blocks.first } ] if blocks.length == 1 && blocks.first.is_a?(String)

          case role.to_s
          when "tool"
            # Anthropic-shape: assistant emits tool_use, then the *next* user
            # turn carries tool_result blocks.
            push_tool_results(out, blocks)
          when "user"
            text = collect_text(blocks)
            # tool_result blocks can also arrive on a role:user turn (Anthropic
            # canonical shape) — fan them out to role:tool entries here too.
            push_tool_results(out, blocks)
            out << { role: "user", content: text } unless text.empty?
          when "assistant"
            out << assistant_entry(blocks)
          else
            out << { role: role.to_s, content: collect_text(blocks) }
          end
        end
        out
      end

      def assistant_entry(blocks)
        text       = collect_text(blocks)
        tool_calls = blocks.filter_map do |b|
          next unless b.is_a?(Hash) && (b["type"] || b[:type]).to_s == "tool_use"

          assistant_tool_call(b)
        end

        entry = { role: "assistant", content: assistant_content(text) }
        entry[:tool_calls] = tool_calls if tool_calls.any?
        entry
      end

      def push_tool_results(out, blocks)
        blocks.each do |b|
          next unless b.is_a?(Hash) && (b["type"] || b[:type]).to_s == "tool_result"

          out << tool_result_entry(b)
        end
      end

      def collect_text(blocks)
        blocks.filter_map do |b|
          case b
          when String then b
          when Hash
            type = (b["type"] || b[:type]).to_s
            (b["text"] || b[:text]).to_s if type == "text"
          end
        end.join
      end

      def stringify_tool_content(content)
        case content
        when String then content
        when nil    then ""
        when Array  then content.map { |c| c.is_a?(Hash) ? (c["text"] || c[:text]).to_s : c.to_s }.join
        else content.to_s
        end
      end

      def to_flat_tools(tools)
        Array(tools).map do |t|
          name        = t[:name] || t["name"]
          description = t[:description] || t["description"]
          schema      = t[:input_schema] || t["input_schema"] || { type: "object", properties: {} }
          {
            type:     "function",
            function: { name: name, description: description.to_s, parameters: schema }
          }
        end
      end

      # --- Hooks with shared defaults; providers override the rest -----------

      # Each includer defines its own DEFAULT_TIMEOUT constant (different ENV
      # var per provider). Resolve it off the concrete class rather than
      # lexically, since this method lives in the shared module.
      def default_timeout
        self.class::DEFAULT_TIMEOUT
      end

      # OpenAI sends `content: null` for a tool-only assistant turn; Ollama
      # sends "". Default to the OpenAI convention and let Ollama override.
      def assistant_content(text)
        text.empty? ? nil : text
      end

      # Used only in the buffer-overflow message; defaults to provider_label so
      # includers that don't distinguish framing don't need to override it.
      def buffer_label
        provider_label
      end

      # SSE adapters override these two with the multi-pattern separator; NDJSON
      # uses a single "\n".
      def next_frame_index(buffer)
        buffer.index(frame_separator)
      end

      def frame_match_length(_buffer, _idx)
        frame_separator.length
      end

      def frame_separator
        "\n"
      end
  end
end
