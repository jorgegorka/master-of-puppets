require "faraday"

module Llm
  # Faraday-driven adapter for OpenAI's /v1/chat/completions streaming endpoint.
  # Reads provider credentials from a ProviderConfig (api_key + base_url +
  # default_model) and yields the same normalized event hashes as Llm::Anthropic
  # so Message::Streamable#apply_stream_event! doesn't need to branch on provider.
  class OpenAi
    include Adapter

    DEFAULT_TIMEOUT = Integer(ENV.fetch("MOP_OPENAI_TIMEOUT", 120))
    DEFAULT_PING_MODEL = "gpt-4o-mini".freeze
    # Soft cap on the SSE reassembly buffer. A misbehaving upstream that never
    # sends a frame separator (\n\n / \r\n\r\n / \r\r) would otherwise grow the
    # buffer unbounded until the process OOMs. Tripping the cap aborts the
    # request with Llm::Error.
    MAX_BUFFER_BYTES = 4 * 1024 * 1024 # 4 MiB

    def initialize(config)
      @config = config
      @conn   = build_connection
    end

    def stream(messages:, tools:, model:, system: nil, session_context: {}, &block)
      payload = {
        model:          model,
        messages:       to_openai_messages(messages, system: system),
        stream:         true,
        stream_options: { include_usage: true }
      }
      payload[:tools] = to_openai_tools(tools) if tools.present?

      state = StreamState.new(&block)
      buffer = +""
      overflowed = false

      response = @conn.post("/v1/chat/completions") do |req|
        req.headers["Authorization"] = "Bearer #{@config.api_key}"
        req.headers["Accept"]        = "text/event-stream"
        req.headers["Content-Type"]  = "application/json"
        req.body                     = JSON.generate(payload)
        req.options.on_data          = lambda do |chunk, _size, _env|
          next if overflowed

          buffer << chunk.to_s
          # SSE spec allows \n\n, \r\n\r\n, or \r\r as frame separators.
          # OpenAI uses \n\n but custom OpenAI-compatible endpoints (e.g. some
          # vLLM / LMStudio builds) emit \r\n line endings.
          while (idx = buffer.index(/\n\n|\r\n\r\n|\r\r/))
            match_len = Regexp.last_match(0).length
            frame = buffer[0...idx]
            buffer.replace(buffer[(idx + match_len)..] || "")
            state.feed(frame)
          end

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

      raise Llm::Error, "OpenAI SSE buffer overflow (#{MAX_BUFFER_BYTES} bytes)" if overflowed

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
      response = @conn.post("/v1/chat/completions") do |req|
        req.headers["Authorization"] = "Bearer #{@config.api_key}"
        req.headers["Content-Type"]  = "application/json"
        req.body = JSON.generate(
          model:      @config.default_model.presence || DEFAULT_PING_MODEL,
          messages:   [ { role: "user", content: "ping" } ],
          max_tokens: 1
        )
      end
      raise Llm::PingFailed, "HTTP #{response.status}" unless response.success?

      true
    rescue Llm::PingFailed
      raise
    rescue => e
      raise Llm::PingFailed, e.message
    end

    private
      # Faraday doesn't raise on 4xx/5xx by default (the raise_error middleware
      # isn't installed here, on purpose — we want to make the rate-limit
      # decision ourselves). Map the relevant statuses to our own error
      # hierarchy so the caller can branch on them.
      def raise_for_status!(response)
        return if response.success?

        if response.status == 429
          retry_after = response.headers["retry-after"].to_i
          retry_after = 30 if retry_after.zero?
          raise Llm::RateLimited.new(retry_after: retry_after, message: "rate limited")
        end

        raise Llm::Error, "OpenAI HTTP #{response.status}: #{response.body.to_s[0, 200]}"
      end

      def build_connection
        base = @config.base_url.presence || "https://api.openai.com"
        Faraday.new(url: base) do |f|
          f.options.timeout      = DEFAULT_TIMEOUT
          f.options.open_timeout = DEFAULT_TIMEOUT
          f.headers["User-Agent"] = "master-of-puppets/phase-7"
          f.adapter Faraday.default_adapter
        end
      end

      # Translate Anthropic-shape messages (array-of-content-blocks) into the
      # flat OpenAI chat-completions shape. system: becomes a leading role:system
      # entry; tool_use blocks become assistant.tool_calls; tool_result blocks
      # become role:tool entries with tool_call_id.
      def to_openai_messages(messages, system:)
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
            # turn carries tool_result blocks. OpenAI wants one role:tool entry
            # per tool_result, addressed by tool_call_id.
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

          {
            id:       b["id"] || b[:id],
            type:     "function",
            function: {
              name:      b["name"] || b[:name],
              arguments: JSON.generate(b["input"] || b[:input] || {})
            }
          }
        end

        entry = { role: "assistant", content: text.empty? ? nil : text }
        entry[:tool_calls] = tool_calls if tool_calls.any?
        entry
      end

      def push_tool_results(out, blocks)
        blocks.each do |b|
          next unless b.is_a?(Hash) && (b["type"] || b[:type]).to_s == "tool_result"

          out << {
            role:         "tool",
            tool_call_id: b["tool_use_id"] || b[:tool_use_id],
            content:      stringify_tool_content(b["content"] || b[:content])
          }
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

      def to_openai_tools(tools)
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

      # Per-stream state machine. Owns the "which block index is currently
      # open" bookkeeping that the OpenAI wire protocol *doesn't* carry but
      # downstream consumers (Message::Streamable) need. Tool-call indices on
      # the wire are reassigned to dense content_block indices so the
      # downstream cursor model stays simple:
      #   - text-then-tools: text=0, tools=1..N
      #   - tools-only:      tools=0..N (no phantom empty text block)
      class StreamState
        def initialize(&block)
          @emit            = block
          @text_started    = false
          @text_open       = false
          @text_closed     = false
          @started         = false
          @tool_slots      = {}     # wire tool_index -> content_block index
          @tool_block_open = {}     # content_block index -> true while open
          @next_block      = 0      # bumped to 1 when (if) a text block opens
          @finish_reason   = nil
          @usage           = nil
        end

        def usage_hash
          {
            prompt_tokens:         @usage&.dig("prompt_tokens").to_i,
            completion_tokens:     @usage&.dig("completion_tokens").to_i,
            cache_read_tokens:     @usage&.dig("prompt_tokens_details", "cached_tokens").to_i,
            cache_creation_tokens: 0,
            finish_reason:         @finish_reason
          }
        end

        # Consume one raw SSE frame (everything before the blank-line separator).
        # Frames may carry multiple `data:` lines per the SSE spec; we
        # concatenate their payloads.
        def feed(frame)
          payload_lines = frame.to_s.lines.filter_map do |line|
            line = line.chomp
            line.start_with?("data:") ? line.sub(/\Adata:\s?/, "") : nil
          end
          return if payload_lines.empty?

          data = payload_lines.join("\n")
          return if data == "[DONE]"

          json = JSON.parse(data)
          handle(json)
        rescue JSON::ParserError
          # Tolerate keep-alives or comment lines. OpenAI doesn't currently
          # send malformed JSON, but be defensive.
          nil
        end

        # Close any blocks still open at end-of-stream and emit message_stop
        # if the server never sent a finish_reason frame.
        def flush!
          close_text_block
          @tool_block_open.each_key { |idx| emit(type: :content_block_stop, index: idx) }
          @tool_block_open.clear
          emit(type: :message_stop, finish_reason: nil) if @started
        end

        private
          def handle(json)
            if (usage = json["usage"])
              @usage = usage
            end

            Array(json["choices"]).each do |choice|
              ensure_message_started(json) unless @started

              delta = choice["delta"] || {}

              # Note: we deliberately do NOT open a text block just because
              # delta["role"] == "assistant" — that would emit a phantom empty
              # text block at index 0 for tool-only responses, diverging from
              # the Anthropic adapter. The guard inside the text-delta branch
              # below handles the real "we got text" case.
              if (text = delta["content"]) && !text.empty?
                start_text_block unless @text_started
                emit(type: :text_delta, index: 0, text: text)
              end

              Array(delta["tool_calls"]).each { |tc| handle_tool_call(tc) }

              finish = choice["finish_reason"]
              handle_finish(finish) if finish
            end
          end

          def ensure_message_started(json)
            @started = true
            emit(
              type:       :message_start,
              message_id: json["id"].to_s,
              model:      json["model"].to_s
            )
          end

          def start_text_block
            return if @text_started

            @text_started = true
            @text_open    = true
            # Claim index 0 for text. If no text ever opens, @next_block stays
            # at 0 and the first tool lands there instead.
            @next_block   = 1 if @next_block.zero?
            emit(type: :content_block_start, index: 0, block: { "type" => "text", "text" => "" })
          end

          def close_text_block
            return unless @text_open

            @text_open   = false
            @text_closed = true
            emit(type: :content_block_stop, index: 0)
          end

          def handle_tool_call(tc)
            wire_index = tc["index"] || 0

            if (id = tc["id"]) && (name = tc.dig("function", "name"))
              # New tool call. Text block (if any) is finished — close it so
              # downstream cursors can advance past index 0.
              close_text_block unless @text_closed
              block_index = @next_block
              @next_block += 1
              @tool_slots[wire_index]      = block_index
              @tool_block_open[block_index] = true
              emit(
                type:  :content_block_start,
                index: block_index,
                block: { "type" => "tool_use", "id" => id, "name" => name, "input" => {} }
              )
            end

            partial = tc.dig("function", "arguments")
            if partial && !partial.empty?
              block_index = @tool_slots[wire_index]
              return unless block_index

              emit(type: :tool_use_input_delta, index: block_index, partial_json: partial)
            end
          end

          def handle_finish(reason)
            @finish_reason = reason
            close_text_block
            @tool_block_open.each_key { |idx| emit(type: :content_block_stop, index: idx) }
            @tool_block_open.clear
            emit(type: :message_delta, finish_reason: reason)
            emit(type: :message_stop, finish_reason: nil)
            @started = false # guard against double-emit if more frames trickle in
          end

          def emit(event)
            @emit.call(event) if @emit
          end
      end
  end
end
