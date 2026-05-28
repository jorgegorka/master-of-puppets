require "test_helper"

module Llm
  # Exercises the shared OpenaiCompatBase machinery through its two concrete
  # includers (Llm::OpenAi and Llm::Ollama): identical Anthropic-shape ->
  # flat-shape translation, and the bounded retry-with-backoff for transient
  # idempotent failures. These complement the provider-specific contracts in
  # open_ai_test.rb / ollama_test.rb.
  class OpenaiCompatBaseTest < ActiveSupport::TestCase
    setup do
      provider_configs(:openai).update!(api_key: "test-key", base_url: "https://api.openai.com")
      @openai = Llm::OpenAi.new(provider_configs(:openai))
      @ollama = Llm::Ollama.new(provider_configs(:ollama))

      # A representative payload that hits every translation branch:
      # system prompt, plain-string user turn, assistant text + tool_use, and a
      # tool_result on the following user turn.
      @messages = [
        { role: "user", content: [ { "type" => "text", "text" => "read R.md" } ] },
        { role: "assistant", content: [
            { "type" => "text", "text" => "ok" },
            { "type" => "tool_use", "id" => "call_xyz", "name" => "read_file", "input" => { "path" => "R.md" } }
          ] },
        { role: "user", content: [
            { "type" => "tool_result", "tool_use_id" => "call_xyz", "content" => "file body" }
          ] }
      ]
      @tools = [ { name: "read_file", description: "Read a file",
                   input_schema: { type: "object", properties: { path: { type: "string" } } } } ]
      @system = "## Skill: filesystem"
    end

    test "both providers translate the same messages+tools through the shared base into the shared flat shape" do
      openai_body = capture_openai_body
      ollama_body = capture_ollama_body

      [ openai_body, ollama_body ].each do |body|
        msgs = body["messages"]

        # system -> leading role:system
        assert_equal "system", msgs[0]["role"]
        assert_equal @system, msgs[0]["content"]

        # plain user turn
        user = msgs.find { |m| m["role"] == "user" }
        assert_equal "read R.md", user["content"]

        # assistant text + a single tool_call
        assistant = msgs.find { |m| m["role"] == "assistant" }
        assert_equal "ok", assistant["content"]
        assert_equal 1, assistant["tool_calls"].length
        assert_equal "read_file", assistant["tool_calls"].first["function"]["name"]

        # tool_result fans out to a role:tool entry
        tool = msgs.find { |m| m["role"] == "tool" }
        assert_equal "file body", tool["content"]

        # tools translate to the shared function-tool shape
        assert_equal "function", body["tools"].first["type"]
        assert_equal "read_file", body["tools"].first["function"]["name"]
      end
    end

    test "provider-specific tool-arg encoding differs: OpenAI string JSON, Ollama hash" do
      openai_body = capture_openai_body
      ollama_body = capture_ollama_body

      openai_args = openai_body["messages"].find { |m| m["role"] == "assistant" }["tool_calls"].first["function"]["arguments"]
      ollama_args = ollama_body["messages"].find { |m| m["role"] == "assistant" }["tool_calls"].first["function"]["arguments"]

      # OpenAI serializes arguments to a JSON string; parsing it yields the hash.
      assert_kind_of String, openai_args
      assert_equal({ "path" => "R.md" }, JSON.parse(openai_args))

      # Ollama keeps arguments as a native hash on the wire.
      assert_equal({ "path" => "R.md" }, ollama_args)
    end

    test "provider-specific tool_result addressing differs: OpenAI carries tool_call_id, Ollama doesn't" do
      openai_tool = capture_openai_body["messages"].find { |m| m["role"] == "tool" }
      ollama_tool = capture_ollama_body["messages"].find { |m| m["role"] == "tool" }

      assert_equal "call_xyz", openai_tool["tool_call_id"]
      refute ollama_tool.key?("tool_call_id"), "Ollama tool messages don't carry tool_call_id"
    end

    test "both adapters send the shared MOP_LLM_MAX_TOKENS cap (OpenAI top-level, Ollama options.num_predict)" do
      assert_equal Llm::OpenaiCompatBase::MAX_TOKENS, capture_openai_body["max_tokens"]
      assert_equal Llm::OpenaiCompatBase::MAX_TOKENS, capture_ollama_body.dig("options", "num_predict")
    end

    test "transient connection failure is retried and then succeeds (OpenAI)" do
      success_body = File.read(Rails.root.join("test/fixtures/files/openai_stream.sse"))
      stub_request(:post, "https://api.openai.com/v1/chat/completions")
        .to_raise(Faraday::ConnectionFailed.new("connection refused"))
        .then
        .to_return(status: 200, body: success_body, headers: { "Content-Type" => "text/event-stream" })

      received = []
      usage = @openai.stub(:sleep, nil) do
        @openai.stream(messages: [ { role: "user", content: "hi" } ], tools: [], model: "gpt-4o") { |e| received << e }
      end

      assert_includes received.map { _1[:type] }, :text_delta
      assert_equal 12, usage[:prompt_tokens]
    end

    test "transient timeout is retried and then succeeds (Ollama)" do
      success_body = File.read(Rails.root.join("test/fixtures/files/ollama_stream.ndjson"))
      stub_request(:post, "http://localhost:11434/api/chat")
        .to_raise(Faraday::TimeoutError.new("execution expired"))
        .then
        .to_return(status: 200, body: success_body, headers: { "Content-Type" => "application/x-ndjson" })

      received = []
      usage = @ollama.stub(:sleep, nil) do
        @ollama.stream(messages: [ { role: "user", content: "hi" } ], tools: [], model: "llama3") { |e| received << e }
      end

      assert_includes received.map { _1[:type] }, :text_delta
      assert_operator usage[:prompt_tokens], :>, 0
    end

    test "persistent transient failure exhausts retries and raises Llm::Error" do
      stub_request(:post, "https://api.openai.com/v1/chat/completions")
        .to_raise(Faraday::ConnectionFailed.new("connection refused"))

      assert_raises(Llm::Error) do
        @openai.stub(:sleep, nil) do
          @openai.stream(messages: [ { role: "user", content: "hi" } ], tools: [], model: "gpt-4o") { |_| }
        end
      end
    end

    test "5xx responses are retried then surface as Llm::Error (OpenAI)" do
      stub_request(:post, "https://api.openai.com/v1/chat/completions")
        .to_return(status: 500, body: "boom").times(3)

      assert_raises(Llm::Error) do
        @openai.stub(:sleep, nil) do
          @openai.stream(messages: [ { role: "user", content: "hi" } ], tools: [], model: "gpt-4o") { |_| }
        end
      end
      # 1 initial + MAX_RETRIES re-issues = 3 requests.
      assert_requested :post, "https://api.openai.com/v1/chat/completions", times: 3
    end

    test "4xx (non-rate-limit) is NOT retried and raises Llm::Error immediately" do
      stub_request(:post, "https://api.openai.com/v1/chat/completions")
        .to_return(status: 400, body: '{"error":{"message":"bad request"}}',
                   headers: { "Content-Type" => "application/json" })

      assert_raises(Llm::Error) do
        @openai.stream(messages: [ { role: "user", content: "hi" } ], tools: [], model: "gpt-4o") { |_| }
      end
      assert_requested :post, "https://api.openai.com/v1/chat/completions", times: 1
    end

    test "RateLimited is NOT retried by the base (handled upstream with Retry-After)" do
      stub_request(:post, "https://api.openai.com/v1/chat/completions")
        .to_return(status: 429, body: "{}", headers: { "Retry-After" => "9", "Content-Type" => "application/json" })

      err = assert_raises(Llm::RateLimited) do
        @openai.stream(messages: [ { role: "user", content: "hi" } ], tools: [], model: "gpt-4o") { |_| }
      end
      assert_equal 9, err.retry_after
      assert_requested :post, "https://api.openai.com/v1/chat/completions", times: 1
    end

    private
      def capture_openai_body
        body = File.read(Rails.root.join("test/fixtures/files/openai_stream.sse"))
        captured = nil
        stub_request(:post, "https://api.openai.com/v1/chat/completions")
          .with { |req| captured = req.body; true }
          .to_return(status: 200, body: body, headers: { "Content-Type" => "text/event-stream" })

        @openai.stream(messages: @messages, tools: @tools, model: "gpt-4o", system: @system) { |_| }
        JSON.parse(captured)
      end

      def capture_ollama_body
        body = File.read(Rails.root.join("test/fixtures/files/ollama_stream.ndjson"))
        captured = nil
        stub_request(:post, "http://localhost:11434/api/chat")
          .with { |req| captured = req.body; true }
          .to_return(status: 200, body: body, headers: { "Content-Type" => "application/x-ndjson" })

        @ollama.stream(messages: @messages, tools: @tools, model: "llama3", system: @system) { |_| }
        JSON.parse(captured)
      end
  end
end
