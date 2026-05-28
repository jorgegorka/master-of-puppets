require "faraday"

module Llm
  # Faraday-driven adapter for OpenAI's /v1/chat/completions streaming endpoint.
  # Reads provider credentials from a ProviderConfig (api_key + base_url +
  # default_model) and yields the same normalized event hashes as Llm::Anthropic
  # so Message::Streamable#apply_stream_event! doesn't need to branch on provider.
  #
  # The Anthropic-shape -> flat-shape translation, connection building, frame
  # reassembly, and retry/backoff live in OpenaiCompatBase; this class supplies
  # only the OpenAI-specific hooks plus the SSE StreamState machine.
  class OpenAi
    include Adapter
    include OpenaiCompatBase

    DEFAULT_TIMEOUT = Integer(ENV.fetch("MOP_OPENAI_TIMEOUT", 120))
    DEFAULT_PING_MODEL = "gpt-4o-mini".freeze
    DEFAULT_BASE_URL = "https://api.openai.com".freeze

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
      def chat_path
        "/v1/chat/completions"
      end

      def default_base_url
        DEFAULT_BASE_URL
      end

      def provider_label
        "OpenAI"
      end

      def buffer_label
        "OpenAI SSE"
      end

      def stream_payload(messages:, tools:, model:, system:)
        payload = {
          model:          model,
          messages:       to_flat_messages(messages, system: system),
          max_tokens:     OpenaiCompatBase::MAX_TOKENS,
          stream:         true,
          stream_options: { include_usage: true }
        }
        payload[:tools] = to_flat_tools(tools) if tools.present?
        payload
      end

      def apply_auth_header!(req)
        req.headers["Authorization"] = "Bearer #{@config.api_key}"
      end

      def accept_header
        "text/event-stream"
      end

      def build_stream_state(&block)
        StreamState.new(&block)
      end

      def assistant_tool_call(block)
        {
          id:       block["id"] || block[:id],
          type:     "function",
          function: {
            name:      block["name"] || block[:name],
            arguments: JSON.generate(block["input"] || block[:input] || {})
          }
        }
      end

      def tool_result_entry(block)
        {
          role:         "tool",
          tool_call_id: block["tool_use_id"] || block[:tool_use_id],
          content:      stringify_tool_content(block["content"] || block[:content])
        }
      end

      # SSE spec allows \n\n, \r\n\r\n, or \r\r as frame separators. OpenAI uses
      # \n\n but custom OpenAI-compatible endpoints (e.g. some vLLM / LMStudio
      # builds) emit \r\n line endings.
      FRAME_SEPARATOR = /\n\n|\r\n\r\n|\r\r/

      def next_frame_index(buffer)
        buffer.index(FRAME_SEPARATOR)
      end

      def frame_match_length(buffer, idx)
        buffer.match(FRAME_SEPARATOR, idx)[0].length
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
