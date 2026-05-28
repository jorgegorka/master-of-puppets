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
  #
  # The Anthropic-shape -> flat-shape translation, connection building, frame
  # reassembly, and retry/backoff live in OpenaiCompatBase; this class supplies
  # only the Ollama-specific hooks plus the NDJSON StreamState machine.
  class Ollama
    include Adapter
    include OpenaiCompatBase

    DEFAULT_TIMEOUT  = Integer(ENV.fetch("MOP_OLLAMA_TIMEOUT", 120))
    DEFAULT_BASE_URL = "http://localhost:11434".freeze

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
      def chat_path
        "/api/chat"
      end

      def default_base_url
        DEFAULT_BASE_URL
      end

      def provider_label
        "Ollama"
      end

      def buffer_label
        "Ollama NDJSON"
      end

      def stream_payload(messages:, tools:, model:, system:)
        payload = {
          model:    model,
          messages: to_flat_messages(messages, system: system),
          stream:   true,
          # Ollama reads max output tokens from options.num_predict, not a
          # top-level max_tokens. Keep the cap consistent across all adapters
          # while honoring Ollama's wire shape.
          options:  { num_predict: OpenaiCompatBase::MAX_TOKENS }
        }
        payload[:tools] = to_flat_tools(tools) if tools.present?
        payload
      end

      # Ollama is unauthenticated by default; only send the header when the
      # caller has configured a key (some hosted Ollama proxies do accept
      # Bearer auth).
      def apply_auth_header!(req)
        req.headers["Authorization"] = "Bearer #{@config.api_key}" if @config.api_key.present?
      end

      def accept_header
        "application/x-ndjson"
      end

      def build_stream_state(&block)
        StreamState.new(&block)
      end

      # Ollama's assistant turn always carries a string content (never null).
      def assistant_content(text)
        text
      end

      def assistant_tool_call(block)
        {
          function: {
            name:      block["name"] || block[:name],
            arguments: block["input"] || block[:input] || {}
          }
        }
      end

      # Ollama doesn't address tool results by id — they're matched positionally,
      # so the role:tool entry carries no tool_call_id.
      def tool_result_entry(block)
        { role: "tool", content: stringify_tool_content(block["content"] || block[:content]) }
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
              # tool_call_ids — see #tool_result_entry, which strips them on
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
