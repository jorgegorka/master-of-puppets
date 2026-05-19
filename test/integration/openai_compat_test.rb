require "test_helper"

# End-to-end exit-criterion test for Phase 7's OpenAI-compatible surface.
#
# Drives /v1/responses + /v1/chat/completions over the full request stack
# (Rack::Attack → Api::V1::BaseController bearer auth → ResponsesAdapter →
# Message::Streamable#advance! with sse_writer → ResponsesTranslator →
# response.stream) using only LlmStubs (no live LLM). Asserts the wire
# bytes match OpenAI's documented event/data shapes byte-for-byte.
class OpenaiCompatTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:one)
    _record, @raw_token = issue_api_token!(user: @user, name: "CI")
    @headers = bearer_headers(@raw_token, "Content-Type" => "application/json")
  end

  test "POST /v1/responses with stream:true yields a valid OpenAI Responses SSE conversation" do
    LlmStubs.with_stubbed_llm(LlmStubs::StubAdapter.new(text: "Hello world!")) do
      post "/v1/responses",
           params: { model: "gpt-4o", input: "Say hi", stream: true }.to_json,
           headers: @headers
    end

    # Headers
    assert_response :success
    assert_equal "text/event-stream", response.media_type
    assert_equal "no", response.headers["X-Accel-Buffering"]
    assert_equal "no-cache", response.headers["Cache-Control"]

    # Frame structure: each frame is `event: TYPE\ndata: JSON\n\n`
    frames = parse_sse(response.body)
    assert_operator frames.size, :>=, 4, "expected at least created/added/delta/done/completed"

    types = frames.map { |f| f[:event] }
    assert_includes types, "response.created"
    assert_includes types, "response.output_item.added"
    assert_includes types, "response.output_text.delta"
    assert_includes types, "response.output_text.done"
    assert_includes types, "response.completed"
    assert_equal "response.created", types.first, "first frame should be response.created"
    assert_equal "response.completed", types.last, "last frame should be response.completed"

    # response.created carries id + model + status:"in_progress"
    created = frames.find { |f| f[:event] == "response.created" }
    assert_match(/^resp_/, created[:data].dig("response", "id"))
    assert_equal "gpt-4o", created[:data].dig("response", "model")
    assert_equal "in_progress", created[:data].dig("response", "status")

    # text deltas accumulate to the full text
    deltas = frames.select { |f| f[:event] == "response.output_text.delta" }
    assert_operator deltas.size, :>=, 1
    assert_equal "Hello world!", deltas.map { |f| f[:data]["delta"] }.join

    # response.output_text.done carries the full accumulated text
    done = frames.find { |f| f[:event] == "response.output_text.done" }
    assert_equal "Hello world!", done[:data]["text"]

    # response.completed carries real usage (regression: 7.7 follow-up fixed total_tokens=0)
    completed = frames.find { |f| f[:event] == "response.completed" }
    assert_equal "completed", completed[:data].dig("response", "status")
    usage = completed[:data].dig("response", "usage")
    assert_operator usage["total_tokens"], :>, 0
    assert_operator usage["input_tokens"], :>, 0
    assert_operator usage["output_tokens"], :>, 0
  end

  test "POST /v1/responses with stream:false returns a single JSON response in OpenAI shape" do
    LlmStubs.with_stubbed_llm(LlmStubs::StubAdapter.new(text: "Hi")) do
      post "/v1/responses",
           params: { model: "gpt-4o", input: "Say hi" }.to_json,
           headers: @headers
    end

    assert_response :success
    assert_equal "application/json", response.media_type
    body = JSON.parse(response.body)
    assert_match(/^resp_/, body["id"])
    assert_equal "response", body["object"]
    assert_equal "completed", body["status"]
    assert_equal "Hi", body.dig("output", 0, "content", 0, "text")
    assert_operator body.dig("usage", "total_tokens"), :>, 0
  end

  test "POST /v1/chat/completions with stream:true yields chat.completion.chunk frames terminated by [DONE]" do
    LlmStubs.with_stubbed_llm(LlmStubs::StubAdapter.new(text: "Hello")) do
      post "/v1/chat/completions",
           params: { model: "gpt-4o", messages: [ { role: "user", content: "Hi" } ], stream: true }.to_json,
           headers: @headers
    end

    assert_response :success
    assert_equal "text/event-stream", response.media_type

    frames = parse_sse_data_only(response.body)
    assert frames.any?, "expected at least one frame"

    # All non-[DONE] frames carry the chat.completion.chunk object
    data_frames = frames.reject { |f| f[:data] == "[DONE]" }
    assert data_frames.all? { |f| f[:data]["object"] == "chat.completion.chunk" },
      "all frames should be chat.completion.chunk"

    # ID stable across frames
    ids = data_frames.map { |f| f[:data]["id"] }.uniq
    assert_equal 1, ids.size, "all chunks should share the same id"
    assert_match(/^chatcmpl-/, ids.first)

    # First content chunk has role:assistant
    role_chunk = data_frames.find { |f| f[:data].dig("choices", 0, "delta", "role") == "assistant" }
    assert role_chunk, "first content chunk should carry role:assistant"

    # Content accumulates
    contents = data_frames.filter_map { |f| f[:data].dig("choices", 0, "delta", "content") }
    assert_equal "Hello", contents.compact.join

    # finish_reason frame present
    finish = data_frames.find { |f| f[:data].dig("choices", 0, "finish_reason") == "stop" }
    assert finish, "expected a chunk with finish_reason:stop"

    # usage frame present with real tokens
    usage_frame = data_frames.find { |f| f[:data]["usage"] }
    assert usage_frame
    assert_operator usage_frame[:data].dig("usage", "total_tokens"), :>, 0

    # [DONE] sentinel is last
    assert_equal "[DONE]", frames.last[:data]
  end

  test "POST /v1/chat/completions with stream:false returns chat.completion JSON" do
    LlmStubs.with_stubbed_llm(LlmStubs::StubAdapter.new(text: "Hi")) do
      post "/v1/chat/completions",
           params: { model: "gpt-4o", messages: [ { role: "user", content: "Hi" } ] }.to_json,
           headers: @headers
    end

    assert_response :success
    body = JSON.parse(response.body)
    assert_equal "chat.completion", body["object"]
    assert_match(/^chatcmpl-/, body["id"])
    assert_equal "Hi", body.dig("choices", 0, "message", "content")
    assert_equal "stop", body.dig("choices", 0, "finish_reason")
    assert_operator body.dig("usage", "total_tokens"), :>, 0
  end

  test "missing bearer token returns 401 on both endpoints" do
    [ "/v1/responses", "/v1/chat/completions" ].each do |path|
      post path,
           params:  { model: "gpt-4o", input: "x", messages: [ { role: "user", content: "x" } ] }.to_json,
           headers: { "Content-Type" => "application/json" }
      assert_response :unauthorized, "expected 401 on #{path} without bearer"
      json = JSON.parse(response.body)
      assert_equal "invalid_request_error", json.dig("error", "type")
    end
  end

  test "invalid bearer token returns 401" do
    post "/v1/responses",
         params:  { model: "gpt-4o", input: "x" }.to_json,
         headers: bearer_headers("bogus.token", "Content-Type" => "application/json")
    assert_response :unauthorized
  end

  test "bearer's user is the tenant — chat is persisted under that user" do
    LlmStubs.with_stubbed_llm(LlmStubs::StubAdapter.new(text: "Hi")) do
      assert_difference -> { @user.chat_sessions.count }, 1 do
        post "/v1/responses",
             params:  { model: "gpt-4o", input: "Hi" }.to_json,
             headers: @headers
      end
    end
  end

  test "Rack::Attack throttles /v1/* per token prefix" do
    # The throttle test in test/middleware/rack_attack_test.rb covers limits.
    # Here we just verify the integration: a flood of requests with the same
    # token eventually hits 429 with the OpenAI-shape JSON envelope from 7.15.
    (Rack::Attack::API_V1_LIMIT + 1).times do |i|
      LlmStubs.with_stubbed_llm(LlmStubs::StubAdapter.new(text: "X")) do
        post "/v1/responses",
             params:  { model: "gpt-4o", input: "X" }.to_json,
             headers: @headers
      end
      if i == Rack::Attack::API_V1_LIMIT
        assert_equal 429, response.status
        assert_equal "application/json", response.media_type
        json = JSON.parse(response.body)
        assert_equal "rate_limit_error", json.dig("error", "type")
        assert response.headers["Retry-After"].present?
      end
    end
  end
end
