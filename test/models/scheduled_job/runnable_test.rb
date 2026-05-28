require "test_helper"

class ScheduledJob::RunnableTest < ActiveSupport::TestCase
  # Adapter that raises Llm::RateLimited mid-stream. Message#advance! catches
  # this, flips the assistant to :rate_limited, and enqueues a background
  # AdvanceJob — it does NOT re-raise — so run_now sees a *normal* return.
  class RateLimitingAdapter
    def stream(**)
      raise Llm::RateLimited.new(retry_after: 30, message: "slow down")
    end
  end

  setup do
    @sj = scheduled_jobs(:daily_digest)
  end

  test "run_now produces a succeeded JobRun with cost + output captured" do
    adapter = LlmStubs::StubAdapter.new(text: "Hello from scheduled job")

    run = nil
    with_stubbed_llm(adapter) do
      assert_difference -> { JobRun.count }, +1 do
        run = @sj.run_now
      end
    end

    assert run.succeeded?, "expected run to be succeeded, was #{run.status}"
    assert_match(/Hello from scheduled job/, run.output)
    assert run.cost_usd.positive?
    assert_equal 12, run.prompt_tokens
    assert_equal 7,  run.completion_tokens
    assert_not_nil run.chat_session
  end

  test "run_now advances next_run_at + last_run_at" do
    adapter = LlmStubs::StubAdapter.new(text: "ok")
    before  = @sj.next_run_at

    with_stubbed_llm(adapter) { @sj.run_now }
    @sj.reload

    assert_not_equal before, @sj.next_run_at
    assert_not_nil @sj.last_run_at
  end

  test "adapter raises → JobRun is :failed with error_message" do
    adapter = LlmStubs::RaisingAdapter.new(message: "boom")

    run = nil
    with_stubbed_llm(adapter) { run = @sj.run_now }

    assert run.failed?, "expected run to be failed, was #{run.status}"
    assert_equal "boom", run.error_message
  end

  test "run_now tracks scheduled_job_run_started and scheduled_job_run_succeeded events" do
    adapter = LlmStubs::StubAdapter.new(text: "done")

    with_stubbed_llm(adapter) { @sj.run_now }

    actions = @sj.events.pluck(:action)
    assert_includes actions, "scheduled_job_run_started"
    assert_includes actions, "scheduled_job_run_succeeded"
  end

  test "run_now truncates output that exceeds MAX_OUTPUT_BYTES" do
    big = "x" * (ScheduledJob::Runnable::MAX_OUTPUT_BYTES + 1024)
    adapter = LlmStubs::StubAdapter.new(text: big)

    run = nil
    with_stubbed_llm(adapter) { run = @sj.run_now }

    assert run.succeeded?
    assert run.output.bytesize <= ScheduledJob::Runnable::MAX_OUTPUT_BYTES + 64,
           "output should be truncated near the cap, got #{run.output.bytesize} bytes"
    assert_match(/truncated/, run.output)
  end

  test "run_now records original byte size when output is truncated" do
    big = "x" * (ScheduledJob::Runnable::MAX_OUTPUT_BYTES + 1024)
    adapter = LlmStubs::StubAdapter.new(text: big)

    run = nil
    with_stubbed_llm(adapter) { run = @sj.run_now }

    assert run.succeeded?
    assert_equal big.bytesize, run.output_truncated_at_bytes,
                 "expected original size #{big.bytesize}, got #{run.output_truncated_at_bytes.inspect}"
  end

  test "run_now leaves output_truncated_at_bytes nil when output fits" do
    adapter = LlmStubs::StubAdapter.new(text: "short")

    run = nil
    with_stubbed_llm(adapter) { run = @sj.run_now }

    assert run.succeeded?
    assert_nil run.output_truncated_at_bytes
  end

  test "rate-limited turn does NOT record a succeeded JobRun with empty output" do
    run = nil
    with_stubbed_llm(RateLimitingAdapter.new) { run = @sj.run_now }

    assert_not run.succeeded?,
               "a deferred (rate-limited) turn must not be captured as succeeded"
    assert run.running?, "expected run to stay :running (deferred), was #{run.status}"
    assert run.output.blank?, "deferred run should not carry hollow output"
  end

  test "rate-limited turn leaves the assistant message :rate_limited" do
    with_stubbed_llm(RateLimitingAdapter.new) { @sj.run_now }

    assistant = ChatSession.order(:created_at).last.messages.where(role: :assistant).last
    assert assistant.rate_limited?, "assistant should be :rate_limited, was #{assistant.status}"
  end

  test "rate-limited turn tracks a run_deferred event and not run_succeeded" do
    with_stubbed_llm(RateLimitingAdapter.new) { @sj.run_now }

    actions = @sj.events.pluck(:action)
    assert_includes actions, "scheduled_job_run_deferred"
    assert_not_includes actions, "scheduled_job_run_succeeded"
  end

  test "rate-limited turn still advances the schedule" do
    before = @sj.next_run_at

    with_stubbed_llm(RateLimitingAdapter.new) { @sj.run_now }
    @sj.reload

    assert_not_equal before, @sj.next_run_at
    assert_not_nil @sj.last_run_at
  end
end
