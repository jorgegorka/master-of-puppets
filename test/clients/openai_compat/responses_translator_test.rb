require "test_helper"

module OpenaiCompat
  class ResponsesTranslatorTest < ActiveSupport::TestCase
    test "message_start emits a response.created frame with model + response id" do
      ctx    = ResponsesTranslator::Context.new
      frames = ResponsesTranslator.translate({ type: :message_start, model: "gpt-4o" }, ctx)

      assert_equal 1, frames.length
      frame = frames.first
      assert_equal "response.created", frame[:event]
      assert_equal "response.created", frame[:data][:type]
      assert_equal "gpt-4o",           frame[:data][:response][:model]
      assert_equal "in_progress",      frame[:data][:response][:status]
      assert_match(/\Aresp_[0-9a-f]+\z/, frame[:data][:response][:id])
      # ctx threads state forward — response_id is reused on completed_frame.
      assert_equal frame[:data][:response][:id], ctx.response_id
    end

    test "content_block_start for a text block emits response.output_item.added" do
      ctx    = ResponsesTranslator::Context.new
      frames = ResponsesTranslator.translate(
        { type: :content_block_start, index: 0, block: { type: "text", text: "" } }, ctx
      )

      assert_equal 1, frames.length
      assert_equal "response.output_item.added", frames.first[:event]
      assert_equal "message", frames.first[:data][:item][:type]
    end

    test "content_block_start for a non-text block emits no frames (tool frames deferred)" do
      ctx    = ResponsesTranslator::Context.new
      frames = ResponsesTranslator.translate(
        { type: :content_block_start, index: 0, block: { type: "tool_use", id: "tu_1" } }, ctx
      )

      assert_equal [], frames
    end

    test "text_delta emits a response.output_text.delta and accumulates text in the context" do
      ctx = ResponsesTranslator::Context.new
      ResponsesTranslator.translate({ type: :text_delta, index: 0, text: "Hello " }, ctx)
      frames = ResponsesTranslator.translate({ type: :text_delta, index: 0, text: "world" }, ctx)

      frame = frames.first
      assert_equal "response.output_text.delta", frame[:event]
      assert_equal "response.output_text.delta", frame[:data][:type]
      assert_equal "world", frame[:data][:delta]
      assert_equal "Hello world", ctx.text_so_far
    end

    test "content_block_stop emits response.output_text.done carrying the cumulative text" do
      ctx = ResponsesTranslator::Context.new
      ResponsesTranslator.translate({ type: :text_delta, index: 0, text: "Hi there" }, ctx)
      frames = ResponsesTranslator.translate({ type: :content_block_stop, index: 0 }, ctx)

      frame = frames.first
      assert_equal "response.output_text.done", frame[:event]
      assert_equal "Hi there", frame[:data][:text]
    end

    # `:message_stop` is intentionally NOT translated — the controller calls
    # `completed_frame` directly AFTER `advance!` returns so usage is read
    # post-`finalize!`. See translator's `translate` docstring.
    test "message_stop returns no frames (controller emits the terminal frame instead)" do
      ctx = ResponsesTranslator::Context.new
      ResponsesTranslator.translate({ type: :message_start, model: "gpt-4o" }, ctx)
      frames = ResponsesTranslator.translate({ type: :message_stop, finish_reason: "end_turn" }, ctx)

      assert_equal [], frames
    end

    test "completed_frame builds response.completed with full text + usage" do
      ctx = ResponsesTranslator::Context.new
      ResponsesTranslator.translate({ type: :message_start, model: "gpt-4o" }, ctx)
      ResponsesTranslator.translate({ type: :text_delta, index: 0, text: "Hi" }, ctx)
      frame = ResponsesTranslator.completed_frame(ctx)

      assert_equal "response.completed", frame[:event]
      response = frame[:data][:response]
      assert_equal "completed", response[:status]
      assert_equal "gpt-4o",    response[:model]
      assert_equal ctx.response_id, response[:id]
      assert_equal "Hi", response[:output].first[:content].first[:text]
      # No assistant_message wired → token counts default to zero.
      assert_equal 0, response[:usage][:input_tokens]
      assert_equal 0, response[:usage][:output_tokens]
      assert_equal 0, response[:usage][:total_tokens]
    end

    test "completed_frame usage pulls token counts off the assistant message" do
      asst = Struct.new(:prompt_tokens, :completion_tokens) do
        def reload
          self
        end
      end.new(11, 4)
      ctx = ResponsesTranslator::Context.new(assistant_message: asst)
      ResponsesTranslator.translate({ type: :message_start, model: "gpt-4o" }, ctx)
      frame = ResponsesTranslator.completed_frame(ctx)

      usage = frame[:data][:response][:usage]
      assert_equal 11, usage[:input_tokens]
      assert_equal 4,  usage[:output_tokens]
      assert_equal 15, usage[:total_tokens]
    end

    test "unknown event types return an empty array (no raise)" do
      ctx = ResponsesTranslator::Context.new
      assert_equal [], ResponsesTranslator.translate({ type: :something_new }, ctx)
    end
  end
end
