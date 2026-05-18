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
