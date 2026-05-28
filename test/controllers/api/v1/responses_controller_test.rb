require "test_helper"

class Api::V1::ResponsesControllerTest < ActionDispatch::IntegrationTest
  setup do
    @record, @raw_token = issue_api_token!(user: users(:one), name: "CI")
  end

  test "stream:true returns SSE frames covering created → delta → completed" do
    LlmStubs.with_stubbed_llm(LlmStubs::StubAdapter.new(text: "Hello world")) do
      post "/v1/responses",
        params:  { model: "gpt-4o", input: "Hi", stream: true }.to_json,
        headers: bearer_headers(@raw_token, "Content-Type" => "application/json")
    end

    assert_response :success
    assert_equal "text/event-stream", response.media_type
    assert_equal "no",                response.headers["X-Accel-Buffering"]
    assert_equal "no-cache",          response.headers["Cache-Control"]

    assert_sse_event response.body, type: "response.created"
    assert_sse_event response.body, type: "response.output_item.added"
    assert_sse_event response.body, type: "response.output_text.delta", contains: "Hello world"
    assert_sse_event response.body, type: "response.output_text.done",  contains: "Hello world"
    assert_sse_event response.body, type: "response.completed",          contains: "Hello world"
  end

  # Regression: the terminal frame must ship real token counts. The translator
  # used to emit `response.completed` on `:message_stop` — fired inside the
  # stream loop, BEFORE `finalize!` writes usage to the DB — so the frame
  # always carried zeros. The controller now emits it after `advance!` returns.
  test "streamed response.completed frame ships non-zero usage" do
    LlmStubs.with_stubbed_llm(LlmStubs::StubAdapter.new(text: "Hello")) do
      post "/v1/responses",
        params:  { model: "gpt-4o", input: "Hi", stream: true }.to_json,
        headers: bearer_headers(@raw_token, "Content-Type" => "application/json")
    end

    frames    = parse_sse(response.body)
    completed = frames.find { |f| f[:event] == "response.completed" }
    assert completed, "response.completed frame must be present"

    usage = completed[:data].dig("response", "usage")
    assert_operator usage["total_tokens"],  :>, 0, "completed frame must carry real usage, not zeros"
    assert_operator usage["input_tokens"],  :>, 0
    assert_operator usage["output_tokens"], :>, 0
  end

  test "stream:false returns a single JSON envelope with assistant output + usage" do
    LlmStubs.with_stubbed_llm(LlmStubs::StubAdapter.new(text: "Hello")) do
      post "/v1/responses",
        params:  { model: "gpt-4o", input: "Hi" }.to_json,
        headers: bearer_headers(@raw_token, "Content-Type" => "application/json")
    end

    assert_response :success
    assert_equal "application/json", response.media_type

    json = JSON.parse(response.body)
    assert_equal "response",  json["object"]
    assert_equal "completed", json["status"]
    assert_equal "gpt-4o",    json["model"]
    assert_match(/\Aresp_/,   json["id"])
    assert_equal "Hello",     json.dig("output", 0, "content", 0, "text")
    assert_kind_of Integer,   json.dig("usage", "total_tokens")
  end

  test "missing model → 400 OpenAI-shape error" do
    post "/v1/responses",
      params:  { input: "Hi" }.to_json,
      headers: bearer_headers(@raw_token, "Content-Type" => "application/json")

    assert_response :bad_request
    json = JSON.parse(response.body)
    assert_equal "invalid_request_error", json.dig("error", "type")
    assert_equal "invalid_request",       json.dig("error", "code")
  end

  test "missing input → 400 OpenAI-shape error" do
    post "/v1/responses",
      params:  { model: "gpt-4o" }.to_json,
      headers: bearer_headers(@raw_token, "Content-Type" => "application/json")

    assert_response :bad_request
    assert_equal "invalid_request_error", JSON.parse(response.body).dig("error", "type")
  end

  test "missing bearer token → 401" do
    post "/v1/responses",
      params:  { model: "gpt-4o", input: "Hi" }.to_json,
      headers: { "Content-Type" => "application/json" }

    assert_response :unauthorized
  end

  test "token without the chat scope → 403 OpenAI-shape error" do
    _scoped, scoped_raw = ApiToken.create_with_secret!(user: users(:one), name: "scoped", scopes: [ "admin" ])
    post "/v1/responses",
      params:  { model: "gpt-4o", input: "Hi" }.to_json,
      headers: bearer_headers(scoped_raw, "Content-Type" => "application/json")

    assert_response :forbidden
    json = JSON.parse(response.body)
    assert_equal "invalid_request_error", json.dig("error", "type")
    assert_equal "insufficient_scope",    json.dig("error", "code")
  end

  test "rate-limited upstream → 429 with Retry-After and rate_limit envelope" do
    adapter = Class.new do
      def stream(**)
        raise Llm::RateLimited.new(retry_after: 3, message: "slow down")
      end
    end.new

    LlmStubs.with_stubbed_llm(adapter) do
      post "/v1/responses",
        params:  { model: "gpt-4o", input: "Hi" }.to_json,
        headers: bearer_headers(@raw_token, "Content-Type" => "application/json")
    end

    assert_response :too_many_requests
    assert response.headers["Retry-After"].present?
    json = JSON.parse(response.body)
    assert_equal "rate_limit_error",    json.dig("error", "type")
    assert_equal "rate_limit_exceeded", json.dig("error", "code")
  end

  test "unexpected upstream failure → 500 server_error envelope" do
    LlmStubs.with_stubbed_llm(LlmStubs::RaisingAdapter.new(error_class: RuntimeError, message: "boom")) do
      post "/v1/responses",
        params:  { model: "gpt-4o", input: "Hi" }.to_json,
        headers: bearer_headers(@raw_token, "Content-Type" => "application/json")
    end

    assert_response :internal_server_error
    json = JSON.parse(response.body)
    assert_equal "server_error", json.dig("error", "type")
    assert_equal "server_error", json.dig("error", "code")
  end

  test "an API-token turn does not expose run_shell even for an admin" do
    _admin_token, admin_raw = ApiToken.create_with_secret!(user: users(:admin), name: "api")

    capturing = Class.new do
      attr_reader :captured_tools
      def stream(messages:, tools:, model:, system: nil, session_context: {})
        @captured_tools = tools
        yield(type: :message_start, message_id: "msg", model: model)
        yield(type: :content_block_start, index: 0, block: { type: "text", text: "" })
        yield(type: :text_delta, index: 0, text: "ok")
        yield(type: :content_block_stop, index: 0)
        yield(type: :message_stop, finish_reason: "end_turn")
        { prompt_tokens: 1, completion_tokens: 1, cache_read_tokens: 0, cache_creation_tokens: 0, finish_reason: "end_turn" }
      end
    end.new

    LlmStubs.with_stubbed_llm(capturing) do
      post "/v1/responses",
        params:  { model: "gpt-4o", input: "Hi" }.to_json,
        headers: bearer_headers(admin_raw, "Content-Type" => "application/json")
    end

    assert_response :success
    tool_names = Array(capturing.captured_tools).map { |t| t[:name] || t["name"] }
    refute_includes tool_names, "run_shell", "API-token turns must never expose run_shell"
  end

  test "stream:false records the chat session + assistant message under the token's user" do
    assert_difference -> { ChatSession.count }, +1 do
      LlmStubs.with_stubbed_llm(LlmStubs::StubAdapter.new(text: "ok")) do
        post "/v1/responses",
          params:  { model: "gpt-4o", input: "Hi" }.to_json,
          headers: bearer_headers(@raw_token, "Content-Type" => "application/json")
      end
    end

    assert_response :success
    chat = ChatSession.order(:created_at).last
    assert_equal users(:one), chat.user
    assert chat.messages.where(role: :assistant).last.completed?
  end
end
