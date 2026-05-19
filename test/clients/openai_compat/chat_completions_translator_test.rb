require "test_helper"

module OpenaiCompat
  class ChatCompletionsTranslatorTest < ActiveSupport::TestCase
    test "message_start sets ctx.id + ctx.model and emits no chunks (role chunk fires on first delta)" do
      ctx    = ChatCompletionsTranslator::Context.new
      chunks = ChatCompletionsTranslator.translate({ type: :message_start, model: "gpt-4o" }, ctx)

      assert_equal [], chunks
      assert_match(/\Achatcmpl-[0-9a-f]+\z/, ctx.id)
      assert_equal "gpt-4o", ctx.model
    end

    test "first text_delta emits the opening role chunk + the content chunk" do
      ctx = ChatCompletionsTranslator::Context.new
      ChatCompletionsTranslator.translate({ type: :message_start, model: "gpt-4o" }, ctx)
      chunks = ChatCompletionsTranslator.translate({ type: :text_delta, text: "Hello" }, ctx)

      assert_equal 2, chunks.length

      role_chunk = chunks.first
      assert_equal "chat.completion.chunk", role_chunk[:object]
      assert_equal ctx.id, role_chunk[:id]
      assert_equal "gpt-4o", role_chunk[:model]
      assert_equal "assistant", role_chunk[:choices].first[:delta][:role]
      assert_equal "",          role_chunk[:choices].first[:delta][:content]
      assert_nil role_chunk[:choices].first[:finish_reason]

      content_chunk = chunks.last
      assert_equal "Hello", content_chunk[:choices].first[:delta][:content]
      assert_nil content_chunk[:choices].first[:finish_reason]
      assert_not_includes content_chunk[:choices].first[:delta].keys, :role,
        "subsequent content chunks must not re-send the role field"
    end

    test "subsequent text_deltas emit only the content chunk (no repeated role chunk)" do
      ctx = ChatCompletionsTranslator::Context.new
      ChatCompletionsTranslator.translate({ type: :message_start, model: "gpt-4o" }, ctx)
      ChatCompletionsTranslator.translate({ type: :text_delta, text: "Hello " }, ctx)

      chunks = ChatCompletionsTranslator.translate({ type: :text_delta, text: "world" }, ctx)

      assert_equal 1, chunks.length
      assert_equal "world", chunks.first[:choices].first[:delta][:content]
      assert_not_includes chunks.first[:choices].first[:delta].keys, :role
    end

    test "all chunks share the same id, created_at, and model" do
      ctx = ChatCompletionsTranslator::Context.new
      ChatCompletionsTranslator.translate({ type: :message_start, model: "gpt-4o" }, ctx)
      first  = ChatCompletionsTranslator.translate({ type: :text_delta, text: "A" }, ctx)
      second = ChatCompletionsTranslator.translate({ type: :text_delta, text: "B" }, ctx)

      ids        = (first + second).map { |c| c[:id] }.uniq
      created    = (first + second).map { |c| c[:created] }.uniq
      models     = (first + second).map { |c| c[:model] }.uniq
      objects    = (first + second).map { |c| c[:object] }.uniq

      assert_equal 1, ids.length
      assert_equal 1, created.length
      assert_equal 1, models.length
      assert_equal [ "chat.completion.chunk" ], objects
    end

    test "unknown event types return [] (no raise)" do
      ctx = ChatCompletionsTranslator::Context.new
      assert_equal [], ChatCompletionsTranslator.translate({ type: :something_new }, ctx)
      assert_equal [], ChatCompletionsTranslator.translate({ type: :message_stop }, ctx)
      assert_equal [], ChatCompletionsTranslator.translate({ type: :content_block_start, block: { type: "text" } }, ctx)
    end

    test "completed_frames returns the finish chunk + the usage chunk (in that order)" do
      asst = Struct.new(:prompt_tokens, :completion_tokens, :error_message) do
        def reload
          self
        end
      end.new(11, 4, nil)
      ctx = ChatCompletionsTranslator::Context.new(assistant_message: asst)
      ChatCompletionsTranslator.translate({ type: :message_start, model: "gpt-4o" }, ctx)

      chunks = ChatCompletionsTranslator.completed_frames(ctx)
      assert_equal 2, chunks.length

      finish = chunks.first
      assert_equal "chat.completion.chunk", finish[:object]
      assert_equal "stop", finish[:choices].first[:finish_reason]
      assert_equal({}, finish[:choices].first[:delta])

      usage = chunks.last
      assert_equal [], usage[:choices]
      assert_equal 11, usage[:usage][:prompt_tokens]
      assert_equal 4,  usage[:usage][:completion_tokens]
      assert_equal 15, usage[:usage][:total_tokens]
    end

    test "completed_frames emits finish_reason: stop even when the assistant has an error_message" do
      # OpenAI's documented finish_reason set is `stop | length | tool_calls |
      # content_filter | function_call` — no "error". Runtime errors surface
      # via HTTP status + error envelope, not by inventing a non-spec
      # finish_reason value on the SSE chunk.
      asst = Struct.new(:prompt_tokens, :completion_tokens, :error_message) do
        def reload
          self
        end
      end.new(0, 0, "boom")
      ctx = ChatCompletionsTranslator::Context.new(assistant_message: asst)

      finish, _usage = ChatCompletionsTranslator.completed_frames(ctx)
      assert_equal "stop", finish[:choices].first[:finish_reason]
    end

    test "completed_frames defaults to zero usage when assistant_message is nil" do
      ctx = ChatCompletionsTranslator::Context.new
      ChatCompletionsTranslator.translate({ type: :message_start, model: "gpt-4o" }, ctx)

      _finish, usage = ChatCompletionsTranslator.completed_frames(ctx)
      assert_equal 0, usage[:usage][:prompt_tokens]
      assert_equal 0, usage[:usage][:completion_tokens]
      assert_equal 0, usage[:usage][:total_tokens]
    end

    test "full_response returns the chat.completion envelope (non-streaming shape)" do
      asst = Struct.new(:prompt_tokens, :completion_tokens, :error_message, :content_blocks, :model) do
        def reload
          self
        end
      end.new(8, 3, nil, [ { "type" => "text", "text" => "Hello world" } ], "gpt-4o")
      ctx = ChatCompletionsTranslator::Context.new(assistant_message: asst, model: "gpt-4o")

      env = ChatCompletionsTranslator.full_response(ctx)

      assert_equal "chat.completion", env[:object]
      assert_equal "gpt-4o",          env[:model]
      assert_kind_of Integer,         env[:created]
      assert_match(/\Achatcmpl-/,     env[:id]) if env[:id].present?

      choice = env[:choices].first
      assert_equal 0, choice[:index]
      assert_equal "assistant",  choice[:message][:role]
      assert_equal "Hello world", choice[:message][:content]
      assert_equal "stop",       choice[:finish_reason]

      assert_equal 8,  env[:usage][:prompt_tokens]
      assert_equal 3,  env[:usage][:completion_tokens]
      assert_equal 11, env[:usage][:total_tokens]
    end

    test "full_response joins multi-block content into a single content string" do
      asst = Struct.new(:prompt_tokens, :completion_tokens, :error_message, :content_blocks, :model) do
        def reload
          self
        end
      end.new(0, 0, nil, [
        { "type" => "text",     "text" => "Hello " },
        { "type" => "tool_use", "id"   => "tu_1" },
        { "type" => "text",     "text" => "world" }
      ], "gpt-4o")
      ctx = ChatCompletionsTranslator::Context.new(assistant_message: asst, model: "gpt-4o")

      env = ChatCompletionsTranslator.full_response(ctx)
      assert_equal "Hello world", env[:choices].first[:message][:content]
    end
  end
end
