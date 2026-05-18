require "test_helper"

module OpenaiCompat
  class ResponsesAdapterTest < ActiveSupport::TestCase
    setup { Current.user = users(:one) }

    test "translates a plain-string input into a user message" do
      chat, assistant = ResponsesAdapter.to_internal(
        { model: "gpt-4o", input: "Hello!" },
        user: users(:one)
      )

      assert_kind_of ChatSession, chat
      assert chat.persisted?
      assert_equal "openai",   chat.provider
      assert_equal "gpt-4o",   chat.model
      assert_equal users(:one), chat.user

      user_msg = chat.messages.where(role: :user).first
      assert_not_nil user_msg
      assert_equal "Hello!", user_msg.content_blocks.first["text"]
      assert user_msg.completed?

      assert assistant.persisted?
      assert assistant.pending?
      assert_equal :assistant, assistant.role.to_sym
    end

    test "translates an array of input items into messages preserving role" do
      chat, _assistant = ResponsesAdapter.to_internal({
        model: "gpt-4o",
        input: [
          { type: "message", role: "user",      content: [ { type: "input_text",  text: "A" } ] },
          { type: "message", role: "assistant", content: [ { type: "output_text", text: "B" } ] },
          { type: "message", role: "user",      content: [ { type: "input_text",  text: "C" } ] }
        ]
      }, user: users(:one))

      # Filter out the trailing pending assistant placeholder that to_internal
      # appends for `advance!` — we only care about the historical turns here.
      roles = chat.messages
                  .where(role: %i[user assistant])
                  .where(status: :completed)
                  .order(:created_at)
                  .pluck(:role)
      assert_equal %w[user assistant user], roles
    end

    test "assistant items in input arrive as completed (not pending) so they aren't re-generated" do
      chat, assistant = ResponsesAdapter.to_internal({
        model: "gpt-4o",
        input: [
          { type: "message", role: "user",      content: [ { type: "input_text",  text: "A" } ] },
          { type: "message", role: "assistant", content: [ { type: "output_text", text: "B" } ] }
        ]
      }, user: users(:one))

      asst_history = chat.messages.where(role: :assistant).order(:created_at).to_a
      # Two assistant rows: the historical one (completed) + the new pending one we return.
      assert_equal 2, asst_history.length
      assert asst_history.first.completed?
      assert asst_history.last.pending?
      assert_equal assistant.id, asst_history.last.id
    end

    test "instructions become a system message" do
      chat, _ = ResponsesAdapter.to_internal({
        model:        "gpt-4o",
        input:        "X",
        instructions: "Be terse."
      }, user: users(:one))

      system_msg = chat.messages.where(role: :system).first
      assert_not_nil system_msg
      assert_equal "Be terse.", system_msg.content_blocks.first["text"]
      assert system_msg.completed?
    end

    test "blank instructions are skipped (no system message created)" do
      chat, _ = ResponsesAdapter.to_internal({
        model:        "gpt-4o",
        input:        "X",
        instructions: ""
      }, user: users(:one))

      assert_equal 0, chat.messages.where(role: :system).count
    end

    test "claude models map to anthropic provider" do
      chat, _ = ResponsesAdapter.to_internal({ model: "claude-opus-4-7", input: "X" }, user: users(:one))
      assert_equal "anthropic", chat.provider
    end

    test "gpt models map to openai provider" do
      chat, _ = ResponsesAdapter.to_internal({ model: "gpt-4o-mini", input: "X" }, user: users(:one))
      assert_equal "openai", chat.provider
    end

    test "o-series openai reasoning models map to openai provider" do
      chat, _ = ResponsesAdapter.to_internal({ model: "o3-mini", input: "X" }, user: users(:one))
      assert_equal "openai", chat.provider
    end

    test "llama models map to ollama provider" do
      chat, _ = ResponsesAdapter.to_internal({ model: "llama3:8b", input: "X" }, user: users(:one))
      assert_equal "ollama", chat.provider
    end

    test "models with a colon tag map to ollama provider" do
      chat, _ = ResponsesAdapter.to_internal({ model: "weirdvendor/something:latest", input: "X" }, user: users(:one))
      assert_equal "ollama", chat.provider
    end

    test "unknown model defaults to openai provider" do
      chat, _ = ResponsesAdapter.to_internal({ model: "weirdmodel", input: "X" }, user: users(:one))
      assert_equal "openai", chat.provider
    end

    test "blank model raises InvalidRequestError" do
      assert_raises(ResponsesAdapter::InvalidRequestError) do
        ResponsesAdapter.to_internal({ model: "", input: "X" }, user: users(:one))
      end
    end

    test "nil model raises InvalidRequestError" do
      assert_raises(ResponsesAdapter::InvalidRequestError) do
        ResponsesAdapter.to_internal({ model: nil, input: "X" }, user: users(:one))
      end
    end

    test "non-string model raises InvalidRequestError" do
      assert_raises(ResponsesAdapter::InvalidRequestError) do
        ResponsesAdapter.to_internal({ model: 42, input: "X" }, user: users(:one))
      end
    end

    test "whitespace-only model raises InvalidRequestError" do
      assert_raises(ResponsesAdapter::InvalidRequestError) do
        ResponsesAdapter.to_internal({ model: "   ", input: "X" }, user: users(:one))
      end
    end

    test "missing input raises InvalidRequestError" do
      assert_raises(ResponsesAdapter::InvalidRequestError) do
        ResponsesAdapter.to_internal({ model: "gpt-4o" }, user: users(:one))
      end
    end

    test "nil input raises InvalidRequestError" do
      assert_raises(ResponsesAdapter::InvalidRequestError) do
        ResponsesAdapter.to_internal({ model: "gpt-4o", input: nil }, user: users(:one))
      end
    end

    test "numeric input raises InvalidRequestError" do
      assert_raises(ResponsesAdapter::InvalidRequestError) do
        ResponsesAdapter.to_internal({ model: "gpt-4o", input: 42 }, user: users(:one))
      end
    end

    test "assistant message is created in :pending state ready for advance!" do
      _chat, assistant = ResponsesAdapter.to_internal({ model: "gpt-4o", input: "X" }, user: users(:one))
      assert assistant.pending?
      assert_equal [], assistant.content_blocks
    end

    test "synthesizes a title from the first user input (truncated to 80 chars)" do
      chat, _ = ResponsesAdapter.to_internal({
        model: "gpt-4o",
        input: "What is the capital of France? " * 20
      }, user: users(:one))

      assert_operator chat.title.length, :<=, 80
      assert chat.title.start_with?("What is the capital of France?")
    end

    test "synthesizes a title from the first array input item" do
      chat, _ = ResponsesAdapter.to_internal({
        model: "gpt-4o",
        input: [
          { type: "message", role: "user", content: [ { type: "input_text", text: "Hello from array" } ] }
        ]
      }, user: users(:one))

      assert_equal "Hello from array", chat.title
    end

    test "falls back to placeholder title when no text can be extracted" do
      chat, _ = ResponsesAdapter.to_internal({
        model: "gpt-4o",
        input: []
      }, user: users(:one))

      assert_equal "API request", chat.title
    end

    test "accepts string-keyed params (controller params shape)" do
      chat, assistant = ResponsesAdapter.to_internal({
        "model"        => "gpt-4o",
        "input"        => "Hello",
        "instructions" => "Be brief."
      }, user: users(:one))

      assert_equal "gpt-4o",  chat.model
      assert_equal "openai",  chat.provider
      assert_equal "Be brief.", chat.messages.where(role: :system).first.content_blocks.first["text"]
      assert_equal "Hello",   chat.messages.where(role: :user).first.content_blocks.first["text"]
      assert assistant.pending?
    end

    test "skips non-message items in the input array" do
      chat, _ = ResponsesAdapter.to_internal({
        model: "gpt-4o",
        input: [
          { type: "file_search_call", id: "fs_1" },
          { type: "message", role: "user", content: [ { type: "input_text", text: "Hi" } ] }
        ]
      }, user: users(:one))

      assert_equal 1, chat.messages.where(role: :user).count
      assert_equal "Hi", chat.messages.where(role: :user).first.content_blocks.first["text"]
    end

    test "ignores request-supplied tools (logs a warning, does not raise)" do
      logger_io = StringIO.new
      original  = Rails.logger
      Rails.logger = Logger.new(logger_io)
      begin
        chat, assistant = ResponsesAdapter.to_internal({
          model: "gpt-4o",
          input: "X",
          tools: [ { type: "function", function: { name: "foo", parameters: {} } } ]
        }, user: users(:one))

        assert chat.persisted?
        assert assistant.pending?
        assert_match(/tools/i, logger_io.string)
      ensure
        Rails.logger = original
      end
    end

    test "to_internal wraps record creation in a transaction (atomic)" do
      # Instrument SQL events; we look for a BEGIN that wraps the create!s.
      # SQLite issues "begin transaction" / "BEGIN" depending on adapter savepoint
      # behavior — we accept either token.
      txn_starts = 0
      subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |_, _, _, _, payload|
        sql = payload[:sql].to_s
        txn_starts += 1 if sql.match?(/\A(BEGIN|begin transaction|SAVEPOINT)/i)
      end

      begin
        ResponsesAdapter.to_internal({ model: "gpt-4o", input: "X" }, user: users(:one))
      ensure
        ActiveSupport::Notifications.unsubscribe(subscriber)
      end

      # Tests run inside Rails' transactional fixtures, so a real BEGIN won't
      # show up — but the inner `transaction do` block becomes a SAVEPOINT.
      # Either way we expect at least one transaction-boundary statement.
      assert_operator txn_starts, :>=, 1,
        "expected to_internal to issue a transaction boundary (BEGIN or SAVEPOINT)"
    end

    test "to_internal rolls back ChatSession + Messages on mid-sequence failure" do
      # Force the assistant `chat_session.messages.create!` to raise by
      # injecting a temporary before_create that fails for pending assistant
      # rows. We use a named method so skip_callback can remove it cleanly.
      Message.class_eval do
        def __raise_on_pending_assistant
          raise ActiveRecord::RecordInvalid.new(self) if role == "assistant" && status == "pending"
        end
      end
      Message.set_callback(:create, :before, :__raise_on_pending_assistant, prepend: true)

      before_chats    = ChatSession.count
      before_messages = Message.count

      assert_raises(ActiveRecord::RecordInvalid) do
        ResponsesAdapter.to_internal({ model: "gpt-4o", input: "X" }, user: users(:one))
      end

      assert_equal before_chats,    ChatSession.count, "ChatSession should not be persisted on failure"
      assert_equal before_messages, Message.count,     "Messages should not be persisted on failure"
    ensure
      Message.skip_callback(:create, :before, :__raise_on_pending_assistant)
      Message.remove_method(:__raise_on_pending_assistant) if Message.method_defined?(:__raise_on_pending_assistant)
    end

    test "system-role items in the input array are skipped (instructions is the canonical system source)" do
      chat, _ = ResponsesAdapter.to_internal({
        model:        "gpt-4o",
        instructions: "Be helpful.",
        input:        [
          { type: "message", role: "system", content: [ { type: "input_text", text: "From input array — should be ignored." } ] },
          { type: "message", role: "user",   content: [ { type: "input_text", text: "Hi" } ] }
        ]
      }, user: users(:one))

      system_msgs = chat.messages.where(role: :system)
      assert_equal 1, system_msgs.count
      assert_equal "Be helpful.", system_msgs.first.content_blocks.first["text"]
    end

    test "system-role items in input array without instructions are skipped (no system message created)" do
      chat, _ = ResponsesAdapter.to_internal({
        model: "gpt-4o",
        input: [
          { type: "message", role: "system", content: [ { type: "input_text", text: "Should be ignored." } ] },
          { type: "message", role: "user",   content: [ { type: "input_text", text: "Hi" } ] }
        ]
      }, user: users(:one))

      assert_equal 0, chat.messages.where(role: :system).count
    end

    test "concatenates multi-block content within a single message item" do
      chat, _ = ResponsesAdapter.to_internal({
        model: "gpt-4o",
        input: [
          {
            type: "message",
            role: "user",
            content: [
              { type: "input_text", text: "Hello " },
              { type: "input_text", text: "world" }
            ]
          }
        ]
      }, user: users(:one))

      user_msg = chat.messages.where(role: :user).first
      assert_equal "Hello world", user_msg.content_blocks.first["text"]
    end
  end
end
