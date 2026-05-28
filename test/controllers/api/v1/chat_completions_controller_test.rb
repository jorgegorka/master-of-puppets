require "test_helper"

class Api::V1::ChatCompletionsControllerTest < ActionDispatch::IntegrationTest
  setup do
    @record, @raw_token = issue_api_token!(user: users(:one), name: "CI")
  end

  test "stream:true returns SSE chunks framed as `data: <json>\\n\\n` (no event: lines)" do
    LlmStubs.with_stubbed_llm(LlmStubs::StubAdapter.new(text: "Hello world")) do
      post "/v1/chat/completions",
        params:  { model: "gpt-4o", messages: [ { role: "user", content: "Hi" } ], stream: true }.to_json,
        headers: bearer_headers(@raw_token, "Content-Type" => "application/json")
    end

    assert_response :success
    assert_equal "text/event-stream", response.media_type
    assert_equal "no",                response.headers["X-Accel-Buffering"]
    assert_equal "no-cache",          response.headers["Cache-Control"]

    # Chat-completions SSE shape: no `event:` lines.
    refute_match(/^event:/, response.body)

    frames = parse_sse_data_only(response.body)
    refute_empty frames, "expected at least one SSE chunk in the response body"

    # Every non-[DONE] chunk is a chat.completion.chunk envelope.
    chunk_envelopes = frames.reject { |f| f[:data] == "[DONE]" }
    chunk_envelopes.each do |f|
      assert_equal "chat.completion.chunk", f[:data]["object"]
      assert f[:data]["id"].to_s.start_with?("chatcmpl-")
    end
  end

  test "stream:true emits the role chunk first, then the content delta carrying the assistant text" do
    LlmStubs.with_stubbed_llm(LlmStubs::StubAdapter.new(text: "Hello world")) do
      post "/v1/chat/completions",
        params:  { model: "gpt-4o", messages: [ { role: "user", content: "Hi" } ], stream: true }.to_json,
        headers: bearer_headers(@raw_token, "Content-Type" => "application/json")
    end

    frames = parse_sse_data_only(response.body).reject { |f| f[:data] == "[DONE]" }

    role_chunk = frames.find { |f| f[:data].dig("choices", 0, "delta", "role") == "assistant" }
    assert role_chunk, "expected a chunk opening with role:assistant"

    content_chunk = frames.find { |f| f[:data].dig("choices", 0, "delta", "content").to_s.include?("Hello world") }
    assert content_chunk, "expected a chunk carrying the assistant content"
  end

  test "stream:true terminates with finish_reason: stop, a usage chunk, then data: [DONE]" do
    LlmStubs.with_stubbed_llm(LlmStubs::StubAdapter.new(text: "Hello")) do
      post "/v1/chat/completions",
        params:  { model: "gpt-4o", messages: [ { role: "user", content: "Hi" } ], stream: true }.to_json,
        headers: bearer_headers(@raw_token, "Content-Type" => "application/json")
    end

    frames = parse_sse_data_only(response.body)

    finish = frames.find { |f| f[:data].is_a?(Hash) && f[:data].dig("choices", 0, "finish_reason") == "stop" }
    assert finish, "expected a chunk with finish_reason: stop"

    usage = frames.find { |f| f[:data].is_a?(Hash) && f[:data]["usage"].is_a?(Hash) }
    assert usage, "expected a chunk carrying usage"
    assert_operator usage[:data]["usage"]["total_tokens"],     :>, 0, "usage chunk must carry real token counts"
    assert_operator usage[:data]["usage"]["prompt_tokens"],    :>, 0
    assert_operator usage[:data]["usage"]["completion_tokens"], :>, 0

    assert_equal "[DONE]", frames.last[:data], "stream must end with the [DONE] sentinel"
  end

  test "stream:false returns a single chat.completion JSON envelope" do
    LlmStubs.with_stubbed_llm(LlmStubs::StubAdapter.new(text: "Hello")) do
      post "/v1/chat/completions",
        params:  { model: "gpt-4o", messages: [ { role: "user", content: "Hi" } ] }.to_json,
        headers: bearer_headers(@raw_token, "Content-Type" => "application/json")
    end

    assert_response :success
    assert_equal "application/json", response.media_type

    json = JSON.parse(response.body)
    assert_equal "chat.completion", json["object"]
    assert_equal "gpt-4o",          json["model"]
    assert_match(/\Achatcmpl-/,     json["id"])

    choice = json["choices"].first
    assert_equal 0, choice["index"]
    assert_equal "assistant", choice["message"]["role"]
    assert_equal "Hello",     choice["message"]["content"]
    assert_equal "stop",      choice["finish_reason"]

    assert_kind_of Integer, json["usage"]["total_tokens"]
    assert_operator json["usage"]["total_tokens"], :>, 0
  end

  test "missing model → 400 OpenAI-shape error" do
    post "/v1/chat/completions",
      params:  { messages: [ { role: "user", content: "Hi" } ] }.to_json,
      headers: bearer_headers(@raw_token, "Content-Type" => "application/json")

    assert_response :bad_request
    json = JSON.parse(response.body)
    assert_equal "invalid_request_error", json.dig("error", "type")
    assert_equal "invalid_request",       json.dig("error", "code")
  end

  test "missing messages → 400 OpenAI-shape error" do
    post "/v1/chat/completions",
      params:  { model: "gpt-4o" }.to_json,
      headers: bearer_headers(@raw_token, "Content-Type" => "application/json")

    assert_response :bad_request
    json = JSON.parse(response.body)
    assert_equal "invalid_request_error", json.dig("error", "type")
  end

  test "empty messages array → 400 OpenAI-shape error" do
    post "/v1/chat/completions",
      params:  { model: "gpt-4o", messages: [] }.to_json,
      headers: bearer_headers(@raw_token, "Content-Type" => "application/json")

    assert_response :bad_request
    assert_equal "invalid_request_error", JSON.parse(response.body).dig("error", "type")
  end

  test "missing bearer token → 401" do
    post "/v1/chat/completions",
      params:  { model: "gpt-4o", messages: [ { role: "user", content: "Hi" } ] }.to_json,
      headers: { "Content-Type" => "application/json" }

    assert_response :unauthorized
  end

  test "stream:false records a chat session + assistant message under the token's user" do
    assert_difference -> { ChatSession.count }, +1 do
      LlmStubs.with_stubbed_llm(LlmStubs::StubAdapter.new(text: "ok")) do
        post "/v1/chat/completions",
          params:  { model: "gpt-4o", messages: [ { role: "user", content: "Hi" } ] }.to_json,
          headers: bearer_headers(@raw_token, "Content-Type" => "application/json")
      end
    end

    assert_response :success
    chat = ChatSession.order(:created_at).last
    assert_equal users(:one), chat.user
    assert chat.messages.where(role: :assistant).last.completed?
  end

  test "token without the chat scope → 403 OpenAI-shape error" do
    _scoped, scoped_raw = ApiToken.create_with_secret!(user: users(:one), name: "scoped", scopes: [ "admin" ])
    post "/v1/chat/completions",
      params:  { model: "gpt-4o", messages: [ { role: "user", content: "Hi" } ] }.to_json,
      headers: bearer_headers(scoped_raw, "Content-Type" => "application/json")

    assert_response :forbidden
    json = JSON.parse(response.body)
    assert_equal "invalid_request_error", json.dig("error", "type")
    assert_equal "insufficient_scope",    json.dig("error", "code")
  end

  test "token scoped to chat is accepted" do
    _scoped, scoped_raw = ApiToken.create_with_secret!(user: users(:one), name: "scoped", scopes: [ "chat" ])
    LlmStubs.with_stubbed_llm(LlmStubs::StubAdapter.new(text: "Hello")) do
      post "/v1/chat/completions",
        params:  { model: "gpt-4o", messages: [ { role: "user", content: "Hi" } ] }.to_json,
        headers: bearer_headers(scoped_raw, "Content-Type" => "application/json")
    end
    assert_response :success
  end

  test "rate-limited upstream → 429 with Retry-After and rate_limit envelope" do
    # RaisingAdapter calls `raise klass, msg`, but Llm::RateLimited requires a
    # retry_after: kwarg — use a tiny adapter that raises a fully-built one.
    adapter = Class.new do
      def stream(**)
        raise Llm::RateLimited.new(retry_after: 3, message: "slow down")
      end
    end.new

    LlmStubs.with_stubbed_llm(adapter) do
      post "/v1/chat/completions",
        params:  { model: "gpt-4o", messages: [ { role: "user", content: "Hi" } ] }.to_json,
        headers: bearer_headers(@raw_token, "Content-Type" => "application/json")
    end

    assert_response :too_many_requests
    assert response.headers["Retry-After"].present?
    json = JSON.parse(response.body)
    assert_equal "rate_limit_error",     json.dig("error", "type")
    assert_equal "rate_limit_exceeded",  json.dig("error", "code")
  end

  test "unexpected upstream failure → 500 server_error envelope" do
    LlmStubs.with_stubbed_llm(LlmStubs::RaisingAdapter.new(error_class: RuntimeError, message: "boom")) do
      post "/v1/chat/completions",
        params:  { model: "gpt-4o", messages: [ { role: "user", content: "Hi" } ] }.to_json,
        headers: bearer_headers(@raw_token, "Content-Type" => "application/json")
    end

    assert_response :internal_server_error
    json = JSON.parse(response.body)
    assert_equal "server_error", json.dig("error", "type")
    assert_equal "server_error", json.dig("error", "code")
  end

  test "multiple system messages are concatenated into the system row (H12 — end-to-end)" do
    LlmStubs.with_stubbed_llm(LlmStubs::StubAdapter.new(text: "ok")) do
      post "/v1/chat/completions",
        params:  {
          model: "gpt-4o",
          messages: [
            { role: "system", content: "You are terse." },
            { role: "system", content: "Reply in French." },
            { role: "user",   content: "Hi" }
          ]
        }.to_json,
        headers: bearer_headers(@raw_token, "Content-Type" => "application/json")
    end

    assert_response :success
    chat   = ChatSession.order(:created_at).last
    system = chat.messages.where(role: :system)
    assert_equal 1, system.count
    assert_equal "You are terse.\n\nReply in French.",
                 system.first.content_blocks.first["text"]
  end
end
