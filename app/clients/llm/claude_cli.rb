require "open3"
require "json"
require "fileutils"
require "shellwords"

module Llm
  # Adapter that drives the `claude` Code CLI as a headless LLM backend so the
  # app can use subscription OAuth (from ~/.claude/) instead of an API key.
  #
  # Unlike the SDK adapters, the CLI is session-based: it owns its own
  # conversation history internally and there is no documented way to inject
  # a message array per turn. We side-step that by:
  #
  #   1. On the first turn for a ChatSession, run `claude -p` with just the
  #      last user message; capture the `session_id` from the system/init
  #      event and persist it (via session_context[:on_session_id].call).
  #   2. On follow-up turns, run `claude -p ... --resume <session_id>` with
  #      just the new user message. The CLI replays prior state itself.
  #
  # The CLI executes its own tools (Read/Edit/Write/Bash/etc.) and emits
  # tool_use + tool_result content blocks back through stream-json. Those
  # land in Message#content_blocks via the same apply_stream_event! pipeline
  # that handles Anthropic events.
  class ClaudeCli
    include Adapter

    BINARY            = ENV.fetch("MOP_CLAUDE_BINARY", "claude")
    DEFAULT_MODEL     = "sonnet".freeze
    DEFAULT_PERM_MODE = "acceptEdits".freeze
    DEFAULT_TOOLS     = %w[Read Edit Write Bash Glob Grep].freeze

    def initialize(config)
      @default_model   = config.default_model.presence || DEFAULT_MODEL
      @permission_mode = config.permission_mode.presence || DEFAULT_PERM_MODE
      @allowed_tools   = config.allowed_tools.presence || DEFAULT_TOOLS
      # api_key is treated as an optional CLAUDE_CODE_OAUTH_TOKEN override; if
      # absent the CLI inherits credentials from ~/.claude/ as the server user.
      @oauth_token     = config.api_key.presence
      @workspace_root  = Pathname.new(Rails.application.config.x.mop_home).join("workspaces")
    end

    def stream(messages:, tools:, model:, system: nil, session_context: {}, &block)
      prompt = extract_last_user_text(messages)
      raise Llm::Error, "claude-cli: no user prompt to send" if prompt.blank?

      cwd  = ensure_session_cwd(session_context)
      argv = build_argv(model: model || @default_model, system: system, session_context: session_context)
      env  = build_env

      state = StreamState.new(block: block, session_context: session_context)
      run_cli(argv: argv, env: env, cwd: cwd, stdin_data: prompt, state: state)
      state.usage_hash
    end

    def ping
      _out, status = Open3.capture2(BINARY, "--version")
      raise Llm::PingFailed, "claude --version exited #{status.exitstatus}" unless status.success?
      true
    rescue Errno::ENOENT
      raise Llm::PingFailed, "claude binary not found at #{BINARY.inspect}"
    end

    private
      def build_argv(model:, system:, session_context:)
        argv = [ BINARY,
                 "-p", "-",
                 "--model", model.to_s,
                 "--output-format", "stream-json",
                 "--verbose",
                 "--permission-mode", @permission_mode,
                 "--allowedTools", Array(@allowed_tools).join(",") ]
        argv += [ "--append-system-prompt", system.to_s ] if system.present?
        if (sid = session_context[:cli_session_id]).present?
          argv += [ "--resume", sid.to_s ]
        end
        argv
      end

      # Env vars the `claude` CLI legitimately needs to run: PATH to find its
      # own helpers, HOME to locate ~/.claude credentials, plus locale/term so
      # the Ink renderer behaves. Everything else (ANTHROPIC_API_KEY, DB URLs,
      # MOP_SUPERVISOR_SOCKET, RAILS_MASTER_KEY, AWS_*, …) is deliberately
      # withheld — see build_env's unsetenv_others.
      ENV_ALLOWLIST = %w[PATH HOME LANG TERM].freeze
      LOCALE_PREFIX = "LC_".freeze

      # popen3 MERGES the returned hash over the FULL parent env, so returning
      # only CLAUDE_CODE_OAUTH_TOKEN would still leak ANTHROPIC_API_KEY,
      # DATABASE_URL, MOP_SUPERVISOR_SOCKET and every other server secret into
      # the spawned `claude`. Build an explicit allowlisted env instead and
      # pair it with unsetenv_others: true at the spawn site so the child sees
      # ONLY these vars. CLAUDE_CODE_OAUTH_TOKEN is added when present so the
      # CLI can authenticate via subscription OAuth.
      def build_env
        env = ENV.slice(*ENV_ALLOWLIST)
        env.merge!(ENV.select { |k, _| k.start_with?(LOCALE_PREFIX) })
        env["CLAUDE_CODE_OAUTH_TOKEN"] = @oauth_token if @oauth_token
        env
      end

      # When the chat is tied to a project (which it always should be
      # post-projects-rollout) the CLI starts inside the project's actual
      # working directory — so `Bash` / `Read` / `Write` operate on the
      # user's real codebase. The per-chat sandbox under
      # `${MOP_HOME}/workspaces/chat-<id>/` remains the fallback for
      # contexts that lack a project (notably one-off integration tests).
      def ensure_session_cwd(session_context)
        if (pwd = session_context[:project_working_directory].presence) && File.directory?(pwd)
          return pwd
        end

        key = session_context[:chat_session_id].presence || "anon-#{Process.pid}"
        dir = @workspace_root.join("chat-#{key}")
        FileUtils.mkdir_p(dir)
        dir.to_s
      end

      # The model produces content blocks; the only thing we actually want
      # from `messages:` is the most recent user message (the CLI replays
      # the rest via --resume). Tool-result messages from earlier turns are
      # ignored — the CLI ran the tool itself and already remembers it.
      def extract_last_user_text(messages)
        last = Array(messages).reverse.find { |m| (m[:role] || m["role"]).to_s == "user" }
        return nil unless last

        Array(last[:content] || last["content"]).filter_map do |b|
          case b
          when String then b
          when Hash
            type = (b["type"] || b[:type]).to_s
            (b["text"] || b[:text]).to_s if type == "text"
          end
        end.join.strip.presence
      end

      def run_cli(argv:, env:, cwd:, stdin_data:, state:)
        Open3.popen3(env, *argv, chdir: cwd, unsetenv_others: true) do |stdin, stdout, stderr, wait|
          stdin.write(stdin_data)
          stdin.close

          # stderr is drained on a side thread to avoid a deadlock if it ever
          # fills before stdout. stdout is consumed on the main thread so that
          # an exception out of state.feed (e.g. an `error_*` result frame
          # raising Llm::Error) propagates straight to the caller instead of
          # disappearing into a worker thread.
          err_buffer = +""
          err_thread = Thread.new { stderr.each_line { |l| err_buffer << l } }
          begin
            stdout.each_line { |line| state.feed(line) }
          ensure
            err_thread.join
          end

          status = wait.value
          unless status.success?
            raise Llm::Error, "claude CLI exit #{status.exitstatus}: #{err_buffer[0, 500]}"
          end
        end
      end

      # Per-stream state machine. Parses the CLI's NDJSON event stream,
      # emits normalized adapter events, captures the session_id on the
      # init frame, and collects usage from the terminal result frame.
      class StreamState
        FINAL_REASON = "end_turn".freeze

        def initialize(block:, session_context:)
          @emit            = block
          @session_context = session_context
          @session_id_seen = false
          @message_started = false
          @open_indices    = []
          @usage           = nil
          @finish_reason   = nil
          @final_subtype   = nil
          @result_text     = nil
          @next_index      = 0
          @blocks_emitted  = false
        end

        def feed(line)
          line = line.to_s.strip
          return if line.empty?

          event = JSON.parse(line)
          handle(event)
        rescue JSON::ParserError
          nil
        end

        def usage_hash
          {
            prompt_tokens:         @usage&.dig("input_tokens").to_i,
            completion_tokens:     @usage&.dig("output_tokens").to_i,
            cache_read_tokens:     @usage&.dig("cache_read_input_tokens").to_i,
            cache_creation_tokens: @usage&.dig("cache_creation_input_tokens").to_i,
            finish_reason:         @finish_reason || @final_subtype || FINAL_REASON
          }
        end

        private
          def handle(event)
            case event["type"]
            when "system"
              handle_system(event)
            when "stream_event"
              handle_stream_event(event["event"] || {})
            when "assistant"
              handle_assistant(event)
            when "result"
              handle_result(event)
            end
          end

          # Claude CLI 2.1.x emits the assistant turn as a single `assistant`
          # frame carrying the full Anthropic-style message (content blocks +
          # usage), rather than the per-token `stream_event` frames the older
          # adapter expected. We translate each content block into the same
          # adapter event sequence (content_block_start / text_delta /
          # content_block_stop) that the SDK adapters emit so apply_stream_event!
          # and the JS chat controller stay completely format-agnostic.
          def handle_assistant(event)
            msg = event["message"] || {}
            Array(msg["content"]).each { |b| emit_block(b) }
            @usage ||= msg["usage"]
          end

          def handle_system(event)
            return unless event["subtype"] == "init"

            sid = event["session_id"] || event.dig("data", "session_id")
            # Persist only when this ChatSession is new to the CLI. On a
            # `--resume` turn the CLI echoes the same session_id back; calling
            # the callback would be a no-op in Streamable but still wasteful.
            if sid.present? && !@session_id_seen && @session_context[:cli_session_id].blank?
              persist_session_id(sid)
            end
            @session_id_seen = true

            model = event.dig("data", "model") || event["model"]
            unless @message_started
              @message_started = true
              emit(type: :message_start, message_id: "claude_cli_#{sid}", model: model.to_s)
            end
          end

          def persist_session_id(sid)
            cb = @session_context[:on_session_id]
            cb.call(sid) if cb.respond_to?(:call)
          end

          def handle_stream_event(inner)
            case inner["type"]
            when "content_block_start"
              idx   = inner["index"].to_i
              block = (inner["content_block"] || {}).deep_dup
              @open_indices |= [ idx ]
              @blocks_emitted = true
              emit(type: :content_block_start, index: idx, block: block)
            when "content_block_delta"
              handle_delta(inner)
            when "content_block_stop"
              idx = inner["index"].to_i
              @open_indices.delete(idx)
              emit(type: :content_block_stop, index: idx)
            when "message_delta"
              reason = inner.dig("delta", "stop_reason")
              @finish_reason = reason if reason
              emit(type: :message_delta, finish_reason: reason)
            when "message_stop"
              emit(type: :message_stop, finish_reason: nil)
            end
          end

          def handle_delta(inner)
            idx   = inner["index"].to_i
            delta = inner["delta"] || {}
            case delta["type"]
            when "text_delta"
              emit(type: :text_delta, index: idx, text: delta["text"].to_s)
            when "thinking_delta"
              emit(type: :thinking_delta, index: idx, thinking: delta["thinking"].to_s)
            when "input_json_delta"
              emit(type: :tool_use_input_delta, index: idx, partial_json: delta["partial_json"].to_s)
            end
          end

          def handle_result(event)
            @final_subtype = event["subtype"]
            @usage         = event["usage"] || @usage || {}
            @result_text   = event["result"]

            # If the CLI hit an error subtype, surface it — Streamable's rescue
            # arm will mark the message :failed and record the audit event.
            if @final_subtype && @final_subtype != "success"
              raise Llm::Error, "claude CLI result: #{@final_subtype} #{@result_text.to_s[0, 200]}"
            end

            # Close any block left open by a malformed/truncated stream — keeps
            # apply_stream_event!'s finalize_block! invariant honest.
            @open_indices.each { |idx| emit(type: :content_block_stop, index: idx) }
            @open_indices.clear

            # Fallback for CLI builds that ship neither stream_event nor an
            # assistant frame (or a malformed stream that swallowed them):
            # synthesize a text block from the result string so the assistant
            # message isn't silently empty.
            if !@blocks_emitted && @result_text.to_s.present?
              idx = next_index
              emit(type: :content_block_start, index: idx, block: { type: "text", text: "" })
              emit(type: :text_delta, index: idx, text: @result_text.to_s)
              emit(type: :content_block_stop, index: idx)
              @blocks_emitted = true
            end

            emit(type: :message_stop, finish_reason: nil) if @message_started
          end

          # Translates a single Anthropic-style content block from an
          # `assistant` frame into the adapter's normalized event sequence.
          # tool_use blocks arrive complete (the CLI already executed the tool
          # in-process), so we emit start+stop with the full block — no
          # input_partial accumulation. Streamable#finalize_block! is a no-op
          # when input_partial is absent (and cli_managed? blocks ToolCall
          # creation either way), so no Ruby-side tool loop kicks in.
          def emit_block(block)
            return unless block.is_a?(Hash)

            case block["type"]
            when "text"
              idx = next_index
              emit(type: :content_block_start, index: idx, block: { type: "text", text: "" })
              emit(type: :text_delta, index: idx, text: block["text"].to_s)
              emit(type: :content_block_stop, index: idx)
              @blocks_emitted = true
            when "thinking"
              idx = next_index
              emit(type: :content_block_start, index: idx, block: { type: "thinking", thinking: "" })
              emit(type: :thinking_delta, index: idx, thinking: block["thinking"].to_s)
              emit(type: :content_block_stop, index: idx)
              @blocks_emitted = true
            when "tool_use"
              idx = next_index
              emit(type: :content_block_start, index: idx, block: block)
              emit(type: :content_block_stop, index: idx)
              @blocks_emitted = true
            end
          end

          def next_index
            i = @next_index
            @next_index += 1
            i
          end

          def emit(event)
            @emit.call(event) if @emit
          end
      end
  end
end
