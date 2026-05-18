require "test_helper"

module Llm
  class OpenAiTest < ActiveSupport::TestCase
    setup do
      provider_configs(:openai).update!(api_key: "test-key", base_url: "https://api.openai.com")
      @adapter = Llm::OpenAi.new(provider_configs(:openai))
    end

    test "stream yields normalized text deltas and returns usage" do
      body = File.read(Rails.root.join("test/fixtures/files/openai_stream.sse"))
      stub_request(:post, "https://api.openai.com/v1/chat/completions")
        .to_return(status: 200, body: body, headers: { "Content-Type" => "text/event-stream" })

      received = []
      usage = @adapter.stream(
        messages: [ { role: "user", content: [ { "type" => "text", "text" => "hi" } ] } ],
        tools:    [],
        model:    "gpt-4o"
      ) { |event| received << event }

      types = received.map { _1[:type] }
      assert_includes types, :message_start
      assert_includes types, :content_block_start
      assert_includes types, :text_delta
      assert_includes types, :content_block_stop
      assert_includes types, :message_delta
      assert_includes types, :message_stop

      text = received.select { _1[:type] == :text_delta }.map { _1[:text] }.join
      assert_equal "Hi there", text

      start_event = received.find { _1[:type] == :message_start }
      assert_equal "chatcmpl-test", start_event[:message_id]
      assert_equal "gpt-4o", start_event[:model]

      assert_equal 12, usage[:prompt_tokens]
      assert_equal 2,  usage[:completion_tokens]
      assert_equal "stop", usage[:finish_reason]
      assert_equal 0, usage[:cache_creation_tokens]
    end

    test "stream emits tool_use content blocks and input deltas" do
      body = File.read(Rails.root.join("test/fixtures/files/openai_stream_tools.sse"))
      stub_request(:post, "https://api.openai.com/v1/chat/completions")
        .to_return(status: 200, body: body, headers: { "Content-Type" => "text/event-stream" })

      received = []
      usage = @adapter.stream(
        messages: [ { role: "user", content: [ { "type" => "text", "text" => "read it" } ] } ],
        tools:    [ { name: "read_file", description: "Read a file",
                      input_schema: { type: "object", properties: { path: { type: "string" } } } } ],
        model:    "gpt-4o"
      ) { |event| received << event }

      tool_start = received.find do |e|
        e[:type] == :content_block_start && e[:block]["type"] == "tool_use"
      end
      assert tool_start, "expected a tool_use content_block_start event"
      assert_equal "call_abc", tool_start[:block]["id"]
      assert_equal "read_file", tool_start[:block]["name"]
      assert_equal 1, tool_start[:index], "tool_use should land on dense block index 1 (text=0)"

      partials = received.select { _1[:type] == :tool_use_input_delta }.map { _1[:partial_json] }
      assert_equal '{"path":"R.md"}', partials.join

      tool_stops = received.select { _1[:type] == :content_block_stop && _1[:index] == 1 }
      assert tool_stops.any?, "expected a content_block_stop for the tool block"

      assert_equal "tool_calls", usage[:finish_reason]
      assert_equal 20, usage[:prompt_tokens]
    end

    test "stream forwards system prompt as a role:system message, not via a kwarg" do
      body = File.read(Rails.root.join("test/fixtures/files/openai_stream.sse"))
      captured_body = nil
      stub_request(:post, "https://api.openai.com/v1/chat/completions")
        .with { |req| captured_body = req.body; true }
        .to_return(status: 200, body: body, headers: { "Content-Type" => "text/event-stream" })

      @adapter.stream(
        messages: [ { role: "user", content: [ { "type" => "text", "text" => "hi" } ] } ],
        tools:    [],
        model:    "gpt-4o",
        system:   "## Skill: filesystem"
      ) { |_| }

      sent = JSON.parse(captured_body)
      assert_equal "system", sent["messages"].first["role"]
      assert_equal "## Skill: filesystem", sent["messages"].first["content"]
      assert_equal "user", sent["messages"].last["role"]
    end

    test "stream translates Anthropic-shape tool_use/tool_result blocks into OpenAI shape" do
      body = File.read(Rails.root.join("test/fixtures/files/openai_stream.sse"))
      captured_body = nil
      stub_request(:post, "https://api.openai.com/v1/chat/completions")
        .with { |req| captured_body = req.body; true }
        .to_return(status: 200, body: body, headers: { "Content-Type" => "text/event-stream" })

      @adapter.stream(
        messages: [
          { role: "user", content: [ { "type" => "text", "text" => "read R.md" } ] },
          { role: "assistant", content: [
              { "type" => "text", "text" => "ok" },
              { "type" => "tool_use", "id" => "call_xyz", "name" => "read_file", "input" => { "path" => "R.md" } }
            ] },
          { role: "user", content: [
              { "type" => "tool_result", "tool_use_id" => "call_xyz", "content" => "file body" }
            ] }
        ],
        tools: [],
        model: "gpt-4o"
      ) { |_| }

      sent = JSON.parse(captured_body)
      msgs = sent["messages"]

      assistant = msgs.find { |m| m["role"] == "assistant" }
      assert_equal "ok", assistant["content"]
      assert_equal 1, assistant["tool_calls"].length
      assert_equal "call_xyz", assistant["tool_calls"].first["id"]
      assert_equal "function", assistant["tool_calls"].first["type"]
      assert_equal "read_file", assistant["tool_calls"].first["function"]["name"]
      assert_equal({ "path" => "R.md" }, JSON.parse(assistant["tool_calls"].first["function"]["arguments"]))

      tool = msgs.find { |m| m["role"] == "tool" }
      assert_equal "call_xyz", tool["tool_call_id"]
      assert_equal "file body", tool["content"]
    end

    test "stream raises Llm::RateLimited with retry_after parsed from header" do
      stub_request(:post, "https://api.openai.com/v1/chat/completions")
        .to_return(status: 429, body: '{"error":{"message":"rate limited"}}',
                   headers: { "Retry-After" => "7", "Content-Type" => "application/json" })

      err = assert_raises(Llm::RateLimited) do
        @adapter.stream(
          messages: [ { role: "user", content: [ { "type" => "text", "text" => "hi" } ] } ],
          tools:    [],
          model:    "gpt-4o"
        ) { |_| }
      end
      assert_equal 7, err.retry_after
    end

    test "stream raises Llm::RateLimited with default retry_after when header missing" do
      stub_request(:post, "https://api.openai.com/v1/chat/completions")
        .to_return(status: 429, body: "{}", headers: { "Content-Type" => "application/json" })

      err = assert_raises(Llm::RateLimited) do
        @adapter.stream(
          messages: [ { role: "user", content: [ { "type" => "text", "text" => "hi" } ] } ],
          tools:    [],
          model:    "gpt-4o"
        ) { |_| }
      end
      assert_equal 30, err.retry_after
    end

    test "stream wraps other Faraday errors as Llm::Error" do
      stub_request(:post, "https://api.openai.com/v1/chat/completions")
        .to_return(status: 500, body: "boom")

      assert_raises(Llm::Error) do
        @adapter.stream(
          messages: [ { role: "user", content: [ { "type" => "text", "text" => "hi" } ] } ],
          tools:    [],
          model:    "gpt-4o"
        ) { |_| }
      end
    end

    test "ping posts a minimal completion request and returns true on success" do
      captured_body = nil
      stub_request(:post, "https://api.openai.com/v1/chat/completions")
        .with { |req| captured_body = req.body; true }
        .to_return(status: 200, body: '{"id":"x","choices":[]}',
                   headers: { "Content-Type" => "application/json" })

      assert_equal true, @adapter.ping
      sent = JSON.parse(captured_body)
      assert_equal 1, sent["max_tokens"]
      assert_equal "gpt-4o", sent["model"]
      assert_equal "user", sent["messages"].first["role"]
    end

    test "ping raises Llm::PingFailed on HTTP error" do
      stub_request(:post, "https://api.openai.com/v1/chat/completions")
        .to_return(status: 401, body: '{"error":{"message":"bad key"}}',
                   headers: { "Content-Type" => "application/json" })

      assert_raises(Llm::PingFailed) { @adapter.ping }
    end

    test "ping raises Llm::PingFailed on network error" do
      stub_request(:post, "https://api.openai.com/v1/chat/completions").to_timeout
      assert_raises(Llm::PingFailed) { @adapter.ping }
    end

    test "raises Llm::Error when buffer grows past MAX_BUFFER_BYTES without a frame separator" do
      # 5 MiB of data: payload with no \n\n terminator — must trip the soft cap.
      big_chunk = "data: " + ("x" * (5 * 1024 * 1024)) + "\n"
      stub_request(:post, "https://api.openai.com/v1/chat/completions")
        .to_return(status: 200, body: big_chunk, headers: { "Content-Type" => "text/event-stream" })

      err = assert_raises(Llm::Error) do
        @adapter.stream(
          messages: [ { role: "user", content: "hi" } ],
          tools:    [],
          model:    "gpt-4o"
        ) { |_e| }
      end
      assert_match(/buffer overflow/, err.message)
    end

    test "tool-only response does not emit a phantom empty text block and tool lands at index 0" do
      body = File.read(Rails.root.join("test/fixtures/files/openai_stream_tool_only.sse"))
      stub_request(:post, "https://api.openai.com/v1/chat/completions")
        .to_return(status: 200, body: body, headers: { "Content-Type" => "text/event-stream" })

      received = []
      @adapter.stream(
        messages: [ { role: "user", content: [ { "type" => "text", "text" => "read it" } ] } ],
        tools:    [ { name: "read_file", description: "Read a file",
                      input_schema: { type: "object", properties: { path: { type: "string" } } } } ],
        model:    "gpt-4o"
      ) { |event| received << event }

      text_starts = received.select do |e|
        e[:type] == :content_block_start && e[:block]["type"] == "text"
      end
      assert_empty text_starts, "expected no text content_block_start for tool-only response"

      assert_empty received.select { _1[:type] == :text_delta },
                   "expected no text_delta events for tool-only response"

      tool_start = received.find do |e|
        e[:type] == :content_block_start && e[:block]["type"] == "tool_use"
      end
      assert tool_start, "expected a tool_use content_block_start event"
      assert_equal 0, tool_start[:index], "tool_use should land at dense index 0 when no text precedes"
      assert_equal "call_only", tool_start[:block]["id"]

      tool_stops = received.select { _1[:type] == :content_block_stop && _1[:index] == 0 }
      assert tool_stops.any?, "expected a content_block_stop at index 0 for the tool block"
    end

    test "handles \\r\\n SSE line endings" do
      body = [
        %(data: {"id":"chatcmpl-crlf","model":"gpt-4o","choices":[{"index":0,"delta":{"role":"assistant","content":""}}]}),
        %(data: {"choices":[{"index":0,"delta":{"content":"hi"}}]}),
        %(data: {"choices":[{"index":0,"finish_reason":"stop","delta":{}}]}),
        %(data: {"usage":{"prompt_tokens":1,"completion_tokens":1,"total_tokens":2}}),
        "data: [DONE]"
      ].map { |l| l + "\r\n\r\n" }.join

      stub_request(:post, "https://api.openai.com/v1/chat/completions")
        .to_return(status: 200, body: body, headers: { "Content-Type" => "text/event-stream" })

      received = []
      usage = @adapter.stream(
        messages: [ { role: "user", content: "x" } ],
        tools:    [],
        model:    "gpt-4o"
      ) { |e| received << e }

      assert_includes received.map { _1[:type] }, :text_delta
      assert_equal "hi", received.find { _1[:type] == :text_delta }[:text]
      assert_equal 1, usage[:prompt_tokens]
      assert_equal 1, usage[:completion_tokens]
    end
  end
end
