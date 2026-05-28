require "test_helper"
require "open3"
require "stringio"
require "ostruct"

module Llm
  class ClaudeCliTest < ActiveSupport::TestCase
    setup do
      @config  = provider_configs(:claude_cli)
      @adapter = Llm::ClaudeCli.new(@config)
    end

    test "first turn captures session_id, emits normalized events, and returns usage" do
      ndjson = [
        { type: "system", subtype: "init", session_id: "sess_abc",
          data: { session_id: "sess_abc", model: "sonnet" } },
        { type: "stream_event",
          event: { type: "content_block_start", index: 0,
                   content_block: { type: "text", text: "" } } },
        { type: "stream_event",
          event: { type: "content_block_delta", index: 0,
                   delta: { type: "text_delta", text: "Hello" } } },
        { type: "stream_event",
          event: { type: "content_block_delta", index: 0,
                   delta: { type: "text_delta", text: " world" } } },
        { type: "stream_event",
          event: { type: "content_block_stop", index: 0 } },
        { type: "stream_event",
          event: { type: "message_delta", delta: { stop_reason: "end_turn" } } },
        { type: "result", subtype: "success", session_id: "sess_abc",
          result: "Hello world",
          usage: { input_tokens: 11, output_tokens: 4,
                   cache_read_input_tokens: 0, cache_creation_input_tokens: 0 },
          total_cost_usd: 0.0001 }
      ].map(&:to_json).join("\n") + "\n"

      captured_sid = nil
      events       = []
      usage        = nil

      recorded = stub_popen3(ndjson) do
        usage = @adapter.stream(
          messages: [ { role: "user", content: [ { "type" => "text", "text" => "Say hi" } ] } ],
          tools:    [],
          model:    "sonnet",
          session_context: {
            chat_session_id: 42,
            cli_session_id:  nil,
            on_session_id:   ->(sid) { captured_sid = sid }
          }
        ) { |e| events << e }
      end

      assert_equal 11, usage[:prompt_tokens]
      assert_equal 4,  usage[:completion_tokens]
      assert_equal "end_turn", usage[:finish_reason]

      assert_equal "sess_abc", captured_sid, "first turn must persist new session_id"
      assert_equal "Say hi",   recorded[:stdin].strip, "last user text must be piped to claude on stdin"

      argv = recorded[:argv]
      assert_includes argv, "-p"
      assert_includes argv, "-"
      assert_includes argv, "--model"
      assert_includes argv, "sonnet"
      assert_includes argv, "--output-format"
      assert_includes argv, "stream-json"
      assert_includes argv, "--permission-mode"
      assert_includes argv, "acceptEdits"
      refute_includes argv, "--resume", "first turn must not pass --resume"

      types = events.map { |e| e[:type] }
      assert_equal %i[message_start content_block_start text_delta text_delta content_block_stop message_delta message_stop], types
      assert events.any? { |e| e[:type] == :text_delta && e[:text] == "Hello" },
             "expected text_delta with 'Hello' in #{events.inspect}"
    end

    test "follow-up turn passes --resume and does not re-capture session_id" do
      captured_sid = nil

      recorded = stub_popen3(result_only_ndjson(session_id: "sess_abc")) do
        @adapter.stream(
          messages: [ { role: "user", content: [ { "type" => "text", "text" => "another" } ] } ],
          tools:    [],
          model:    "sonnet",
          session_context: {
            chat_session_id: 42,
            cli_session_id:  "sess_abc",
            on_session_id:   ->(sid) { captured_sid = sid }
          }
        ) { |_e| }
      end

      argv = recorded[:argv]
      assert_includes argv, "--resume"
      resume_idx = argv.index("--resume")
      assert_equal "sess_abc", argv[resume_idx + 1]
      assert_nil captured_sid, "follow-up must not overwrite an existing session_id"
    end

    test "result subtype != success raises Llm::Error" do
      ndjson = { type: "result", subtype: "error_during_execution",
                 result: "tool exploded", session_id: "sess_abc" }.to_json + "\n"

      assert_raises(Llm::Error) do
        stub_popen3(ndjson) do
          @adapter.stream(
            messages: [ { role: "user", content: [ { "type" => "text", "text" => "do it" } ] } ],
            tools:   [], model: "sonnet",
            session_context: { chat_session_id: 1 }
          ) { |_e| }
        end
      end
    end

    # Claude CLI 2.1.x emits the assistant turn as a single `assistant` frame
    # carrying the full Anthropic-style message instead of per-token
    # `stream_event` frames. Without this branch the adapter silently dropped
    # the response and Message ended up :completed with content_blocks: [].
    test "assistant frame is translated into content_block + text_delta events" do
      ndjson = [
        { type: "system", subtype: "init", session_id: "sess_xyz", model: "sonnet" },
        { type: "assistant", message: {
            id: "msg_1", model: "claude-sonnet-4-6",
            content: [ { type: "text", text: "Hey there, Jorge!" } ],
            usage: { input_tokens: 2, output_tokens: 8 }
        } },
        { type: "result", subtype: "success", session_id: "sess_xyz",
          result: "Hey there, Jorge!",
          usage: { input_tokens: 2, output_tokens: 8,
                   cache_read_input_tokens: 0, cache_creation_input_tokens: 0 } }
      ].map(&:to_json).join("\n") + "\n"

      events = []
      usage  = nil
      stub_popen3(ndjson) do
        usage = @adapter.stream(
          messages: [ { role: "user", content: [ { "type" => "text", "text" => "Hi" } ] } ],
          tools: [], model: "sonnet",
          session_context: { chat_session_id: 99, cli_session_id: nil,
                             on_session_id: ->(_) { } }
        ) { |e| events << e }
      end

      types = events.map { |e| e[:type] }
      assert_includes types, :content_block_start
      assert_includes types, :text_delta
      assert_includes types, :content_block_stop
      assert_includes types, :message_stop
      assert events.any? { |e| e[:type] == :text_delta && e[:text] == "Hey there, Jorge!" },
             "expected the assistant text to be emitted as a text_delta in #{events.inspect}"
      assert_equal 2, usage[:prompt_tokens]
      assert_equal 8, usage[:completion_tokens]
    end

    # Defensive fallback: if a future CLI build ships only `result` (no
    # assistant or stream_event frames) the adapter must still surface the
    # text rather than commit an empty completed message.
    test "result-only stream synthesizes a text block from result.result" do
      ndjson = [
        { type: "system", subtype: "init", session_id: "sess_solo", model: "sonnet" },
        { type: "result", subtype: "success", session_id: "sess_solo",
          result: "Fallback text",
          usage: { input_tokens: 1, output_tokens: 2 } }
      ].map(&:to_json).join("\n") + "\n"

      events = []
      stub_popen3(ndjson) do
        @adapter.stream(
          messages: [ { role: "user", content: [ { "type" => "text", "text" => "hi" } ] } ],
          tools: [], model: "sonnet",
          session_context: { chat_session_id: 100, cli_session_id: nil,
                             on_session_id: ->(_) { } }
        ) { |e| events << e }
      end

      assert events.any? { |e| e[:type] == :text_delta && e[:text] == "Fallback text" },
             "expected a synthesized text_delta when no content blocks streamed"
    end

    # SECURITY: popen3 merges the returned env hash over the parent env, so the
    # adapter must build an explicit allowlist AND pass unsetenv_others: true,
    # otherwise the spawned `claude` inherits ANTHROPIC_API_KEY, DATABASE_URL,
    # MOP_SUPERVISOR_SOCKET and every other server secret.
    test "spawned env is allowlisted and passes unsetenv_others, withholding secrets" do
      secrets = {
        "ANTHROPIC_API_KEY"     => "sk-ant-should-not-leak",
        "DATABASE_URL"          => "postgres://should-not-leak",
        "MOP_SUPERVISOR_SOCKET" => "/tmp/should-not-leak.sock",
        "RAILS_MASTER_KEY"      => "should-not-leak",
        "AWS_SECRET_ACCESS_KEY" => "should-not-leak"
      }

      recorded = with_env(secrets.merge("PATH" => "/usr/bin", "HOME" => "/home/mop")) do
        stub_popen3(result_only_ndjson(session_id: "sess_env")) do
          @adapter.stream(
            messages: [ { role: "user", content: [ { "type" => "text", "text" => "hi" } ] } ],
            tools: [], model: "sonnet",
            session_context: { chat_session_id: 7, cli_session_id: nil, on_session_id: ->(_) { } }
          ) { |_e| }
        end
      end

      env  = recorded[:env]
      opts = recorded[:opts]

      assert_equal true, opts[:unsetenv_others],
                   "must pass unsetenv_others: true so the child does not inherit the parent env"

      secrets.each_key do |k|
        refute env.key?(k), "secret #{k} must not be passed to the spawned claude process"
      end

      assert_equal "/usr/bin",  env["PATH"], "PATH must be forwarded so claude can run"
      assert_equal "/home/mop", env["HOME"], "HOME must be forwarded for ~/.claude credentials"
    end

    test "oauth token is added to the allowlisted env when configured" do
      @config.api_key = "oauth-tok-123"
      adapter = Llm::ClaudeCli.new(@config)

      recorded = stub_popen3(result_only_ndjson(session_id: "sess_oauth")) do
        adapter.stream(
          messages: [ { role: "user", content: [ { "type" => "text", "text" => "hi" } ] } ],
          tools: [], model: "sonnet",
          session_context: { chat_session_id: 8, cli_session_id: nil, on_session_id: ->(_) { } }
        ) { |_e| }
      end

      assert_equal "oauth-tok-123", recorded[:env]["CLAUDE_CODE_OAUTH_TOKEN"]
    end

    test "blank prompt raises before invoking the CLI" do
      popen3_invoked = false
      fake = ->(*_args, **_opts, &_block) { popen3_invoked = true }

      Open3.stub :popen3, fake do
        assert_raises(Llm::Error) do
          @adapter.stream(
            messages: [ { role: "assistant", content: [] } ],
            tools:   [], model: "sonnet",
            session_context: { chat_session_id: 1 }
          ) { |_e| }
        end
      end

      refute popen3_invoked, "popen3 should not be invoked when there is no user text"
    end

    private
      # Temporarily set env vars for the duration of the block, restoring the
      # prior values (including absence) afterwards. Used to plant fake secrets
      # in the parent env so we can assert the adapter withholds them.
      def with_env(vars)
        previous = vars.keys.index_with { |k| ENV[k] }
        vars.each { |k, v| ENV[k] = v }
        yield
      ensure
        previous.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
      end

      # Stub Open3.popen3 so the adapter sees canned NDJSON on stdout and a
      # successful wait status. Returns a hash with :argv and :stdin captured
      # from the invocation so callers can assert on them.
      def stub_popen3(stdout_text)
        recorder = { argv: nil, stdin: "", env: nil, opts: {} }
        fake = ->(*args, **opts, &block) {
          recorder[:env]  = args[0]
          recorder[:argv] = args[1..]
          recorder[:opts] = opts
          stdin_buf = +""
          stdin_io  = Object.new
          stdin_io.define_singleton_method(:write) { |data| stdin_buf << data.to_s }
          stdin_io.define_singleton_method(:close) { }
          stdout_io = StringIO.new(stdout_text)
          stderr_io = StringIO.new("")
          status    = OpenStruct.new(success?: true, exitstatus: 0)
          wait_thr  = OpenStruct.new(value: status)

          block.call(stdin_io, stdout_io, stderr_io, wait_thr)
          recorder[:stdin] = stdin_buf
        }

        Open3.stub :popen3, fake do
          yield
        end

        recorder
      end

      def result_only_ndjson(session_id:)
        [
          { type: "system", subtype: "init", session_id: session_id,
            data: { session_id: session_id, model: "sonnet" } },
          { type: "stream_event", event: { type: "message_stop" } },
          { type: "result", subtype: "success", session_id: session_id,
            result: "ok",
            usage: { input_tokens: 1, output_tokens: 1,
                     cache_read_input_tokens: 0, cache_creation_input_tokens: 0 } }
        ].map(&:to_json).join("\n") + "\n"
      end
  end
end
