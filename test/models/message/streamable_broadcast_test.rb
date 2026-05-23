require "test_helper"

class Message::StreamableBroadcastTest < ActionCable::Channel::TestCase
  # Regression: prior to this broadcast, `advance!`'s rescue block flipped
  # status to :failed in the DB silently. The JS chat controller only learns
  # the turn ended via ChatChannel events, so without it the UI stayed
  # "Streaming…" forever and required a reload to reveal the failure.
  test "advance! broadcasts an error event on rescue StandardError" do
    provider_configs(:anthropic).update!(api_key: "test")
    session = chat_sessions(:one)
    assistant = session.messages.create!(
      role: :assistant, status: :pending, content_blocks: [],
      model: "claude-opus-4-7", provider: "anthropic"
    )

    fake_adapter = Object.new
    fake_adapter.define_singleton_method(:stream) do |**_, &_b|
      raise RuntimeError, "boom"
    end
    assistant.define_singleton_method(:llm_adapter) { fake_adapter }

    stream = "chat:#{session.to_gid_param}"
    assert_broadcasts(stream, 1) do
      assert_raises(RuntimeError) { assistant.advance! }
    end
  end
end
