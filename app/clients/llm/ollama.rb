require "faraday"
require "securerandom"

module Llm
  # Faraday-driven adapter for Ollama's /api/chat streaming endpoint.
  # Ollama is unauthenticated by default (it's a local-network service) so
  # no Authorization header is sent. The wire format is NDJSON — one JSON
  # object per line, terminated by "\n" — not SSE.
  #
  # Events are normalized to the same hash shape yielded by Llm::Anthropic
  # and Llm::OpenAi so Message::Streamable#apply_stream_event! doesn't need
  # to branch on provider.
  class Ollama
    include Adapter

    DEFAULT_TIMEOUT  = Integer(ENV.fetch("MOP_OLLAMA_TIMEOUT", 120))
    DEFAULT_BASE_URL = "http://localhost:11434".freeze
    # Soft cap on the NDJSON reassembly buffer. A misbehaving upstream that
    # never sends a "\n" terminator would otherwise grow the buffer unbounded
    # until the process OOMs. Tripping the cap aborts the request with
    # Llm::Error.
    MAX_BUFFER_BYTES = 4 * 1024 * 1024 # 4 MiB

    def initialize(config)
      @config = config
      @conn   = build_connection
    end

    def stream(messages:, tools:, model:, system: nil, session_context: {}, &block)
      payload = {
        model:    model,
        messages: to_ollama_messages(messages, system: system),
        stream:   true
      }
      payload[:tools] = to_ollama_tools(tools) if tools.present?

      state = StreamState.new(&block)
      buffer = +""
      overflowed = false

      response = @conn.post("/api/chat") do |req|
        # Ollama is unauthenticated by default; only send the header when
        # the caller has configured a key (some hosted Ollama proxies do
        # accept Bearer auth).
        req.headers["Authorization"] = "Bearer #{@config.api_key}" if @config.api_key.present?
        req.headers["Content-Type"]  = "application/json"
        req.headers["Accept"]        = "application/x-ndjson"
        req.body                     = JSON.generate(payload)
        req.options.on_data          = lambda do |chunk, _size, _env|
          next if overflowed

          buffer << chunk.to_s
          while (idx = buffer.index("\n"))
            line = buffer[0...idx]
            buffer.replace(buffer[(idx + 1)..] || "")
            state.feed(line)
          end

          # Soft cap. Raising here is unreliable — net-http's read_chunk
          # loop may swallow the exception depending on Ruby version. Set
          # a flag, drain the rest of the response cheaply, then raise
          # after the request returns.
          if buffer.bytesize > MAX_BUFFER_BYTES
            overflowed = true
            buffer.clear
          end
        end
      end

      raise Llm::Error, "Ollama NDJSON buffer overflow (#{MAX_BUFFER_BYTES} bytes)" if overflowed

      raise_for_status!(response)

      state.feed(buffer) if buffer.length.positive?
      state.flush!

      state.usage_hash
    rescue Llm::Error
      raise
    rescue Faraday::Error => e
      raise Llm::Error, e.message
    end

    def ping
      response = @conn.get("/api/tags")
      raise Llm::PingFailed, "HTTP #{response.status}" unless response.success?

      true
    rescue Llm::PingFailed
      raise
    rescue => e
      raise Llm::PingFailed, e.message
    end

    private
      # Faraday doesn't raise on 4xx/5xx by default — keep parity with the
      # OpenAI adapter and map non-2xx to our own error hierarchy. While a
      # local Ollama instance won't return 429, Phase 7's openai-compatible
      # scope means callers may route through a hosted/proxied Ollama
      # gateway that *does* enforce rate limits — honor Retry-After there.
      def raise_for_status!(response)
        return if response.success?

        if response.status == 429
          retry_after = response.headers["retry-after"].to_i
          retry_after = 30 if retry_after.zero?
          raise Llm::RateLimited.new(retry_after: retry_after, message: "rate limited")
        end

        raise Llm::Error, "Ollama HTTP #{response.status}: #{response.body.to_s[0, 200]}"
      end

      def build_connection
        base = @config.base_url.presence || DEFAULT_BASE_URL
        Faraday.new(url: base) do |f|
          f.options.timeout      = DEFAULT_TIMEOUT
          f.options.open_timeout = DEFAULT_TIMEOUT
          f.headers["User-Agent"] = "master-of-puppets/phase-7"
          f.adapter Faraday.default_adapter
        end
      end

      # Translate Anthropic-shape messages (array-of-content-blocks) into the
      # flat Ollama chat shape (closer to OpenAI but without tool_call_id).
      # system: becomes a leading role:system entry; tool_use blocks become
      # assistant.tool_calls; tool_result blocks become role:tool entries
      # (Ollama doesn't address them by id — they're matched positionally).
      def to_ollama_messages(messages, system:)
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
            push_tool_results(out, blocks)
          when "user"
            text = collect_text(blocks)
            # tool_result blocks can also arrive on a role:user turn
            # (Anthropic canonical shape) — fan them out to role:tool entries.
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

          {
            function: {
              name:      b["name"] || b[:name],
              arguments: b["input"] || b[:input] || {}
            }
          }
        end

        entry = { role: "assistant", content: text }
        entry[:tool_calls] = tool_calls if tool_calls.any?
        entry
      end

      def push_tool_results(out, blocks)
        blocks.each do |b|
          next unless b.is_a?(Hash) && (b["type"] || b[:type]).to_s == "tool_result"

          out << { role: "tool", content: stringify_tool_content(b["content"] || b[:content]) }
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

      def to_ollama_tools(tools)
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

      # Per-stream state machine. Mirrors Llm::OpenAi::StreamState but adapted
      # to Ollama's wire shape: each NDJSON line carries a full "message"
      # object (role + optional content + optional tool_calls) rather than
      # incremental deltas. Tool calls in particular arrive complete in one
      # line — there is no partial_json streaming.
      #
      # Block index assignment mirrors the OpenAI adapter:
      #   - text-then-tools: text=0, tools=1..N
      #   - tools-only:      tools=0..N (no phantom empty text block)
      class StreamState
        def initialize(&block)
          @emit            = block
          @text_started    = false
          @text_open       = false
          @text_closed     = false
          @started         = false
          @next_block      = 0
          @open_tool_blocks = []
          @finish_reason   = nil
          @prompt_tokens   = 0
          @completion_tokens = 0
        end

        def usage_hash
          {
            prompt_tokens:         @prompt_tokens,
            completion_tokens:     @completion_tokens,
            cache_read_tokens:     0,
            cache_creation_tokens: 0,
            finish_reason:         @finish_reason
          }
        end

        # Consume one NDJSON line.
        def feed(line)
          line = line.to_s.chomp
          return if line.empty?

          json = JSON.parse(line)
          handle(json)
        rescue JSON::ParserError
          # Tolerate keep-alives or partial lines.
          nil
        end

        # Close any blocks still open at end-of-stream and emit message_stop
        # if the server never sent a `done: true` frame.
        def flush!
          close_text_block
          close_open_tool_blocks
          emit(type: :message_stop, finish_reason: nil) if @started
          @started = false
        end

        private
          def handle(json)
            ensure_message_started(json) unless @started

            message = json["message"] || {}

            if (text = message["content"]) && !text.empty?
              start_text_block unless @text_started
              emit(type: :text_delta, index: 0, text: text)
            end

            tool_calls = Array(message["tool_calls"])
            handle_tool_calls(tool_calls) if tool_calls.any?

            handle_done(json) if json["done"]
          end

          def ensure_message_started(json)
            @started = true
            emit(
              type:       :message_start,
              message_id: "ollama-#{SecureRandom.hex(6)}",
              model:      json["model"].to_s
            )
          end

          def start_text_block
            return if @text_started

            @text_started = true
            @text_open    = true
            @next_block   = 1 if @next_block.zero?
            emit(type: :content_block_start, index: 0, block: { "type" => "text", "text" => "" })
          end

          def close_text_block
            return unless @text_open

            @text_open   = false
            @text_closed = true
            emit(type: :content_block_stop, index: 0)
          end

          def close_open_tool_blocks
            @open_tool_blocks.each { |idx| emit(type: :content_block_stop, index: idx) }
            @open_tool_blocks.clear
          end

          # Ollama emits each tool_call as a complete object in a single
          # NDJSON line: {function: {name:, arguments: {...}}}. There's no
          # incremental partial_json — but downstream consumers want the same
          # event shape, so we emit content_block_start, tool_use_input_delta
          # (with the full arguments JSON), and content_block_stop in sequence.
          def handle_tool_calls(tool_calls)
            close_text_block unless @text_closed

            tool_calls.each do |tc|
              fn        = tc["function"] || {}
              name      = fn["name"]
              next unless name

              # The id is opaque to Ollama (its wire format never carries
              # tool_call_ids — see to_ollama_messages, which strips them on
              # the way out) and is consumed only internally: Message::Streamable
              # stores it on tool_calls.provider_tool_id to correlate
              # tool_use ↔ tool_result. Any per-stream-unique value is
              # sufficient, so we synthesize one when Ollama doesn't supply it.
              id        = tc["id"] || "ollama_tc_#{SecureRandom.hex(4)}"
              arguments = fn["arguments"]
              json_args = arguments.is_a?(String) ? arguments : JSON.generate(arguments || {})

              block_index = @next_block
              @next_block += 1

              emit(
                type:  :content_block_start,
                index: block_index,
                block: { "type" => "tool_use", "id" => id, "name" => name, "input" => {} }
              )
              emit(type: :tool_use_input_delta, index: block_index, partial_json: json_args)
              emit(type: :content_block_stop, index: block_index)
            end
          end

          def handle_done(json)
            @finish_reason = json["done_reason"]
            @prompt_tokens     = json["prompt_eval_count"].to_i
            @completion_tokens = json["eval_count"].to_i

            close_text_block
            close_open_tool_blocks
            emit(type: :message_delta, finish_reason: @finish_reason)
            emit(type: :message_stop, finish_reason: nil)
            @started = false # guard against double-emit if more frames trickle in
          end

          def emit(event)
            @emit.call(event) if @emit
          end
      end
  end
end
