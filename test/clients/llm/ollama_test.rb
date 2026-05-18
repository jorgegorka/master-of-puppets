require "test_helper"

module Llm
  class OllamaTest < ActiveSupport::TestCase
    setup do
      @adapter = Llm::Ollama.new(provider_configs(:ollama))
    end

    test "stream yields normalized text deltas and returns usage" do
      body = File.read(Rails.root.join("test/fixtures/files/ollama_stream.ndjson"))
      stub_request(:post, "http://localhost:11434/api/chat")
        .to_return(status: 200, body: body, headers: { "Content-Type" => "application/x-ndjson" })

      received = []
      usage = @adapter.stream(
        messages: [ { role: "user", content: [ { "type" => "text", "text" => "hi" } ] } ],
        tools:    [],
        model:    "llama3"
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
      assert_match(/\Aollama-[0-9a-f]{12}\z/, start_event[:message_id])
      assert_equal "llama3", start_event[:model]

      assert_equal 12, usage[:prompt_tokens]
      assert_equal 2,  usage[:completion_tokens]
      assert_equal 0,  usage[:cache_read_tokens]
      assert_equal 0,  usage[:cache_creation_tokens]
      assert_equal "stop", usage[:finish_reason]
    end

    test "stream emits tool_use content blocks and full-args input delta" do
      body = File.read(Rails.root.join("test/fixtures/files/ollama_stream_tools.ndjson"))
      stub_request(:post, "http://localhost:11434/api/chat")
        .to_return(status: 200, body: body, headers: { "Content-Type" => "application/x-ndjson" })

      received = []
      usage = @adapter.stream(
        messages: [ { role: "user", content: [ { "type" => "text", "text" => "read it" } ] } ],
        tools:    [ { name: "read_file", description: "Read a file",
                      input_schema: { type: "object", properties: { path: { type: "string" } } } } ],
        model:    "llama3"
      ) { |event| received << event }

      tool_start = received.find do |e|
        e[:type] == :content_block_start && e[:block]["type"] == "tool_use"
      end
      assert tool_start, "expected a tool_use content_block_start event"
      assert_equal "read_file", tool_start[:block]["name"]
      assert_match(/\Aollama_tc_[0-9a-f]{8}\z/, tool_start[:block]["id"])
      assert_equal 1, tool_start[:index], "tool_use should land on dense block index 1 (text=0)"

      partials = received.select { _1[:type] == :tool_use_input_delta }.map { _1[:partial_json] }
      assert_equal({ "path" => "R.md" }, JSON.parse(partials.join))

      tool_stops = received.select { _1[:type] == :content_block_stop && _1[:index] == 1 }
      assert tool_stops.any?, "expected a content_block_stop for the tool block"

      assert_equal "tool_calls", usage[:finish_reason]
      assert_equal 20, usage[:prompt_tokens]
      assert_equal 8,  usage[:completion_tokens]
    end

    test "tool-only response does not emit a phantom empty text block and tool lands at index 0" do
      body = File.read(Rails.root.join("test/fixtures/files/ollama_stream_tool_only.ndjson"))
      stub_request(:post, "http://localhost:11434/api/chat")
        .to_return(status: 200, body: body, headers: { "Content-Type" => "application/x-ndjson" })

      received = []
      @adapter.stream(
        messages: [ { role: "user", content: [ { "type" => "text", "text" => "read it" } ] } ],
        tools:    [ { name: "read_file", description: "Read a file",
                      input_schema: { type: "object", properties: { path: { type: "string" } } } } ],
        model:    "llama3"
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

      tool_stops = received.select { _1[:type] == :content_block_stop && _1[:index] == 0 }
      assert tool_stops.any?, "expected a content_block_stop at index 0 for the tool block"
    end

    test "stream translates Anthropic-shape messages: system + tool_use + tool_result" do
      body = File.read(Rails.root.join("test/fixtures/files/ollama_stream.ndjson"))
      captured_body = nil
      stub_request(:post, "http://localhost:11434/api/chat")
        .with { |req| captured_body = req.body; true }
        .to_return(status: 200, body: body, headers: { "Content-Type" => "application/x-ndjson" })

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
        tools:  [],
        model:  "llama3",
        system: "## Skill: filesystem"
      ) { |_| }

      sent = JSON.parse(captured_body)
      msgs = sent["messages"]

      assert_equal "system",  msgs[0]["role"]
      assert_equal "## Skill: filesystem", msgs[0]["content"]
      assert_equal "user",    msgs[1]["role"]
      assert_equal "read R.md", msgs[1]["content"]

      assistant = msgs.find { |m| m["role"] == "assistant" }
      assert_equal "ok", assistant["content"]
      assert_equal 1, assistant["tool_calls"].length
      # Ollama doesn't use id/type/tool_call_id — just function.name + arguments.
      refute assistant["tool_calls"].first.key?("id"), "Ollama tool_calls shouldn't carry id"
      assert_equal "read_file", assistant["tool_calls"].first["function"]["name"]
      assert_equal({ "path" => "R.md" }, assistant["tool_calls"].first["function"]["arguments"])

      tool = msgs.find { |m| m["role"] == "tool" }
      assert tool, "expected a role:tool entry for the tool_result"
      assert_equal "file body", tool["content"]
      refute tool.key?("tool_call_id"), "Ollama tool messages don't carry tool_call_id"
    end

    test "stream wraps 5xx responses as Llm::Error" do
      stub_request(:post, "http://localhost:11434/api/chat")
        .to_return(status: 500, body: "boom")

      assert_raises(Llm::Error) do
        @adapter.stream(
          messages: [ { role: "user", content: [ { "type" => "text", "text" => "hi" } ] } ],
          tools:    [],
          model:    "llama3"
        ) { |_| }
      end
    end

    test "stream raises Llm::RateLimited on 429 with Retry-After" do
      stub_request(:post, "http://localhost:11434/api/chat")
        .to_return(status: 429, headers: { "Retry-After" => "7" })

      err = assert_raises(Llm::RateLimited) do
        @adapter.stream(messages: [ { role: "user", content: "x" } ], tools: [], model: "llama3") { |_e| }
      end
      assert_equal 7, err.retry_after
    end

    test "stream raises Llm::RateLimited with default retry_after when header missing" do
      stub_request(:post, "http://localhost:11434/api/chat").to_return(status: 429)

      err = assert_raises(Llm::RateLimited) do
        @adapter.stream(messages: [ { role: "user", content: "x" } ], tools: [], model: "llama3") { |_e| }
      end
      assert_equal 30, err.retry_after
    end

    test "handles NDJSON stream without trailing newline" do
      body = File.read(Rails.root.join("test/fixtures/files/ollama_stream.ndjson")).chomp
      refute body.end_with?("\n"), "fixture must be chomped for this test to be meaningful"

      stub_request(:post, "http://localhost:11434/api/chat")
        .to_return(status: 200, body: body, headers: { "Content-Type" => "application/x-ndjson" })

      received = []
      usage = @adapter.stream(messages: [ { role: "user", content: "hi" } ], tools: [], model: "llama3") { |e| received << e }
      types = received.map { _1[:type] }
      assert_includes types, :message_stop
      assert_operator usage[:prompt_tokens], :>, 0
      assert_operator usage[:completion_tokens], :>, 0
    end

    test "raises Llm::Error when buffer grows past MAX_BUFFER_BYTES without a newline" do
      # 5 MiB of data with no \n terminator — must trip the soft cap.
      big_chunk = "x" * (5 * 1024 * 1024)
      stub_request(:post, "http://localhost:11434/api/chat")
        .to_return(status: 200, body: big_chunk, headers: { "Content-Type" => "application/x-ndjson" })

      err = assert_raises(Llm::Error) do
        @adapter.stream(
          messages: [ { role: "user", content: "hi" } ],
          tools:    [],
          model:    "llama3"
        ) { |_| }
      end
      assert_match(/buffer overflow/, err.message)
    end

    test "ping hits /api/tags and returns true on success" do
      stub_request(:get, "http://localhost:11434/api/tags")
        .to_return(status: 200, body: '{"models":[]}',
                   headers: { "Content-Type" => "application/json" })

      assert_equal true, @adapter.ping
    end

    test "ping raises Llm::PingFailed on HTTP error" do
      stub_request(:get, "http://localhost:11434/api/tags")
        .to_return(status: 500, body: "boom")

      assert_raises(Llm::PingFailed) { @adapter.ping }
    end

    test "ping raises Llm::PingFailed on network error" do
      stub_request(:get, "http://localhost:11434/api/tags").to_timeout
      assert_raises(Llm::PingFailed) { @adapter.ping }
    end

    test "stream omits Authorization header when api_key is blank" do
      body = File.read(Rails.root.join("test/fixtures/files/ollama_stream.ndjson"))
      captured_headers = nil
      stub_request(:post, "http://localhost:11434/api/chat")
        .with { |req| captured_headers = req.headers; true }
        .to_return(status: 200, body: body, headers: { "Content-Type" => "application/x-ndjson" })

      @adapter.stream(
        messages: [ { role: "user", content: [ { "type" => "text", "text" => "hi" } ] } ],
        tools:    [],
        model:    "llama3"
      ) { |_| }

      refute captured_headers.key?("Authorization"),
             "Authorization header should not be sent when api_key is blank"
    end
  end
end
