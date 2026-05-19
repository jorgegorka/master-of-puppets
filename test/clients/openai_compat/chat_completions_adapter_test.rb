require "test_helper"

module OpenaiCompat
  class ChatCompletionsAdapterTest < ActiveSupport::TestCase
    setup { Current.user = users(:one) }

    test "translates a four-message conversation into the expected chat session shape" do
      chat, assistant = ChatCompletionsAdapter.to_internal({
        model: "gpt-4o",
        messages: [
          { role: "system",    content: "You are helpful." },
          { role: "user",      content: "Hello" },
          { role: "assistant", content: "Hi! How can I help?" },
          { role: "user",      content: "Tell me a joke." }
        ]
      }, user: users(:one))

      assert_kind_of ChatSession, chat
      assert chat.persisted?
      assert_equal "openai", chat.provider
      assert_equal "gpt-4o", chat.model
      assert_equal users(:one), chat.user

      system_msg = chat.messages.where(role: :system).first
      assert_not_nil system_msg
      assert_equal "You are helpful.", system_msg.content_blocks.first["text"]
      assert system_msg.completed?

      history = chat.messages
                    .where(role: %i[user assistant])
                    .where(status: :completed)
                    .order(:created_at)
                    .to_a
      assert_equal %w[user assistant user], history.map { |m| m.role.to_s }
      assert_equal [ "Hello", "Hi! How can I help?", "Tell me a joke." ],
                   history.map { |m| m.content_blocks.first["text"] }

      assert assistant.persisted?
      assert assistant.pending?
      assert_equal :assistant, assistant.role.to_sym
      assert_equal [], assistant.content_blocks
    end

    test "multiple role:system messages are concatenated with \\n\\n (H12)" do
      chat, _assistant = ChatCompletionsAdapter.to_internal({
        model: "gpt-4o",
        messages: [
          { role: "system", content: "You are terse." },
          { role: "system", content: "You speak only French." },
          { role: "user",   content: "Bonjour" }
        ]
      }, user: users(:one))

      system_msgs = chat.messages.where(role: :system)
      assert_equal 1, system_msgs.count, "multiple system entries should collapse into a single row"
      assert_equal "You are terse.\n\nYou speak only French.",
                   system_msgs.first.content_blocks.first["text"]
    end

    test "single role:system message becomes one system row (no extra separator)" do
      chat, _ = ChatCompletionsAdapter.to_internal({
        model: "gpt-4o",
        messages: [
          { role: "system", content: "Be brief." },
          { role: "user",   content: "Hi" }
        ]
      }, user: users(:one))

      assert_equal "Be brief.",
                   chat.messages.where(role: :system).first.content_blocks.first["text"]
    end

    test "no system messages → no system row created" do
      chat, _ = ChatCompletionsAdapter.to_internal({
        model: "gpt-4o",
        messages: [ { role: "user", content: "Hi" } ]
      }, user: users(:one))

      assert_equal 0, chat.messages.where(role: :system).count
    end

    test "empty messages array raises InvalidRequestError" do
      assert_raises(ChatCompletionsAdapter::InvalidRequestError) do
        ChatCompletionsAdapter.to_internal(
          { model: "gpt-4o", messages: [] },
          user: users(:one)
        )
      end
    end

    test "missing messages key raises InvalidRequestError" do
      assert_raises(ChatCompletionsAdapter::InvalidRequestError) do
        ChatCompletionsAdapter.to_internal({ model: "gpt-4o" }, user: users(:one))
      end
    end

    test "non-array messages raises InvalidRequestError" do
      assert_raises(ChatCompletionsAdapter::InvalidRequestError) do
        ChatCompletionsAdapter.to_internal(
          { model: "gpt-4o", messages: "Hello" },
          user: users(:one)
        )
      end
    end

    test "missing model raises InvalidRequestError" do
      assert_raises(ChatCompletionsAdapter::InvalidRequestError) do
        ChatCompletionsAdapter.to_internal(
          { messages: [ { role: "user", content: "Hi" } ] },
          user: users(:one)
        )
      end
    end

    test "blank model raises InvalidRequestError" do
      assert_raises(ChatCompletionsAdapter::InvalidRequestError) do
        ChatCompletionsAdapter.to_internal(
          { model: "   ", messages: [ { role: "user", content: "Hi" } ] },
          user: users(:one)
        )
      end
    end

    test "non-string model raises InvalidRequestError" do
      assert_raises(ChatCompletionsAdapter::InvalidRequestError) do
        ChatCompletionsAdapter.to_internal(
          { model: 42, messages: [ { role: "user", content: "Hi" } ] },
          user: users(:one)
        )
      end
    end

    test "claude models map to anthropic provider (via ModelInference)" do
      chat, _ = ChatCompletionsAdapter.to_internal({
        model: "claude-opus-4-7",
        messages: [ { role: "user", content: "Hi" } ]
      }, user: users(:one))
      assert_equal "anthropic", chat.provider
    end

    test "ollama models map to ollama provider (via ModelInference)" do
      chat, _ = ChatCompletionsAdapter.to_internal({
        model: "llama3:8b",
        messages: [ { role: "user", content: "Hi" } ]
      }, user: users(:one))
      assert_equal "ollama", chat.provider
    end

    test "unknown models default to openai provider" do
      chat, _ = ChatCompletionsAdapter.to_internal({
        model: "weirdmodel",
        messages: [ { role: "user", content: "Hi" } ]
      }, user: users(:one))
      assert_equal "openai", chat.provider
    end

    test "synthesizes title from the first user message (truncated to 80 chars)" do
      chat, _ = ChatCompletionsAdapter.to_internal({
        model: "gpt-4o",
        messages: [
          { role: "system", content: "Sys" },
          { role: "user",   content: "What is the capital of France? " * 20 }
        ]
      }, user: users(:one))

      assert_operator chat.title.length, :<=, 80
      assert chat.title.start_with?("What is the capital of France?")
    end

    test "falls back to placeholder title when there's no user message" do
      chat, _ = ChatCompletionsAdapter.to_internal({
        model: "gpt-4o",
        messages: [ { role: "assistant", content: "Already replied" } ]
      }, user: users(:one))

      assert_equal "API request", chat.title
    end

    test "accepts string-keyed params (controller params shape)" do
      chat, assistant = ChatCompletionsAdapter.to_internal({
        "model" => "gpt-4o",
        "messages" => [
          { "role" => "system", "content" => "Be brief." },
          { "role" => "user",   "content" => "Hello" }
        ]
      }, user: users(:one))

      assert_equal "gpt-4o", chat.model
      assert_equal "openai", chat.provider
      assert_equal "Be brief.", chat.messages.where(role: :system).first.content_blocks.first["text"]
      assert_equal "Hello",     chat.messages.where(role: :user).first.content_blocks.first["text"]
      assert assistant.pending?
    end

    test "accepts multimodal-style content arrays for text content" do
      chat, _ = ChatCompletionsAdapter.to_internal({
        model: "gpt-4o",
        messages: [
          {
            role: "user",
            content: [
              { type: "text", text: "Hello " },
              { type: "text", text: "world" }
            ]
          }
        ]
      }, user: users(:one))

      user_msg = chat.messages.where(role: :user).first
      assert_equal "Hello world", user_msg.content_blocks.first["text"]
    end

    test "tool-role messages are dropped with a warning" do
      out = capture_logger do
        ChatCompletionsAdapter.to_internal({
          model: "gpt-4o",
          messages: [
            { role: "system",    content: "You are helpful." },
            { role: "user",      content: "Run the thing" },
            { role: "assistant", content: "Calling tool" },
            { role: "tool",      content: "tool result text" }
          ]
        }, user: users(:one))
      end

      chat = out[:result].first

      assert_equal 1, chat.messages.where(role: :system).count
      history = chat.messages
                    .where(role: %i[user assistant])
                    .where(status: :completed)
                    .order(:created_at)
                    .to_a
      assert_equal %w[user assistant], history.map { |m| m.role.to_s }
      assert_equal 0, chat.messages.where(role: :tool).count if Message.roles.key?("tool")
      assert_match(/tool/i, out[:log])
    end

    test "assistant messages with tool_calls (no content) are skipped with warning" do
      out = capture_logger do
        ChatCompletionsAdapter.to_internal(
          {
            model: "gpt-4o",
            messages: [
              { role: "user",      content: "what's the weather?" },
              { role: "assistant", content: nil, tool_calls: [ { id: "call_x", function: { name: "get_weather", arguments: "{}" } } ] },
              { role: "tool",      tool_call_id: "call_x", content: "sunny" },
              { role: "user",      content: "thanks!" }
            ]
          },
          user: users(:one)
        )
      end

      chat = out[:result].first
      roles = chat.messages.order(:created_at).pluck(:role)
      # original 2 user + the pending assistant; tool & assistant-w/-tool_calls skipped
      assert_equal %w[user user assistant], roles
      assert_match(/tool/i, out[:log])
    end

    test "assistant messages with tool_calls AND content keep the content, warn on dropped tool_calls" do
      out = capture_logger do
        ChatCompletionsAdapter.to_internal(
          {
            model: "gpt-4o",
            messages: [
              { role: "user",      content: "what's the weather?" },
              { role: "assistant", content: "let me check", tool_calls: [ { id: "call_x", function: { name: "get_weather", arguments: "{}" } } ] }
            ]
          },
          user: users(:one)
        )
      end

      chat = out[:result].first
      completed_assistants = chat.messages.where(role: :assistant, status: :completed).order(:created_at).to_a
      assert_equal 1, completed_assistants.length
      assert_equal "let me check", completed_assistants.first.content_blocks.first["text"]
      assert_match(/tool/i, out[:log])
    end

    test "ignores request-supplied tools (logs a warning, does not raise)" do
      logger_io = StringIO.new
      original  = Rails.logger
      Rails.logger = Logger.new(logger_io)
      begin
        chat, assistant = ChatCompletionsAdapter.to_internal({
          model: "gpt-4o",
          messages: [ { role: "user", content: "Hi" } ],
          tools: [ { type: "function", function: { name: "foo", parameters: {} } } ]
        }, user: users(:one))

        assert chat.persisted?
        assert assistant.pending?
        assert_match(/tools/i, logger_io.string)
      ensure
        Rails.logger = original
      end
    end

    test "wraps record creation in a transaction (atomic on failure)" do
      Message.class_eval do
        def __raise_on_pending_assistant
          raise ActiveRecord::RecordInvalid.new(self) if role == "assistant" && status == "pending"
        end
      end
      Message.set_callback(:create, :before, :__raise_on_pending_assistant, prepend: true)

      before_chats    = ChatSession.count
      before_messages = Message.count

      assert_raises(ActiveRecord::RecordInvalid) do
        ChatCompletionsAdapter.to_internal({
          model: "gpt-4o",
          messages: [ { role: "user", content: "Hi" } ]
        }, user: users(:one))
      end

      assert_equal before_chats,    ChatSession.count
      assert_equal before_messages, Message.count
    ensure
      Message.skip_callback(:create, :before, :__raise_on_pending_assistant)
      Message.remove_method(:__raise_on_pending_assistant) if Message.method_defined?(:__raise_on_pending_assistant)
    end

    test "skips messages with unknown roles silently" do
      chat, _ = ChatCompletionsAdapter.to_internal({
        model: "gpt-4o",
        messages: [
          { role: "user",     content: "Hi" },
          { role: "function", content: "old-style function role — ignored" }
        ]
      }, user: users(:one))

      roles = chat.messages.where(status: :completed).pluck(:role)
      assert_includes roles, "user"
      assert_not_includes roles, "function"
    end

    private

    def capture_logger
      io  = StringIO.new
      old = Rails.logger
      Rails.logger = ActiveSupport::TaggedLogging.new(Logger.new(io))
      result = yield
      { log: io.string, result: result }
    ensure
      Rails.logger = old
    end
  end
end
