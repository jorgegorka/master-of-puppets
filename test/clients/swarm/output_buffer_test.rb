require "test_helper"
require "support/method_stub"

class Swarm::OutputBufferTest < ActiveSupport::TestCase
  test "consume returns and clears buffered content" do
    buf = Swarm::OutputBuffer.new
    buf.instance_variable_get(:@buffers)[42] << "hello"
    buf.instance_variable_get(:@buffers)[42] << " world"
    assert_equal "hello world", buf.consume(42)
    assert_equal "", buf.consume(42)
  end

  test "enforce_cap evicts oldest bytes" do
    buf = Swarm::OutputBuffer.new
    buf.instance_variable_get(:@buffers)[1] << "x" * (Swarm::OutputBuffer::MAX_BUFFER_BYTES + 100)
    buf.send(:enforce_cap, 1)
    assert_equal Swarm::OutputBuffer::MAX_BUFFER_BYTES, buf.instance_variable_get(:@buffers)[1].bytesize
  end

  test "drain re-encodes binary FIFO bytes as UTF-8 and scrubs partial codepoints" do
    Current.user = users(:one)
    asg = SwarmAssignment.create!(swarm_mission: swarm_missions(:alpha),
                                  agent_profile: agent_profiles(:backend),
                                  task: "T")

    reader, writer = IO.pipe
    reader.binmode
    writer.binmode
    # "café" — the trailing 0xC3 is the first byte of a 2-byte sequence (é),
    # split off so the chunk ends mid-codepoint. scrub! must replace it.
    writer.write("caf\xC3".b)
    writer.close

    buf = Swarm::OutputBuffer.new
    buf.instance_variable_get(:@fifos)[asg.id] = reader

    captured_chunk = nil
    with_singleton_method(SwarmChannel, :broadcast_to, ->(_target, payload) {
      captured_chunk = payload[:chunk]
    }) do
      with_singleton_method(Swarm::TmuxBridge, :ensure_pipe, ->(_a) { { ok: true } }) do
        buf.drain(asg)
      end
    end

    assert_equal Encoding::UTF_8, captured_chunk.encoding
    assert_predicate captured_chunk, :valid_encoding?,
                     "broadcast chunk must be valid UTF-8 so JSON.generate doesn't warn / json 3.0 doesn't raise"
    assert captured_chunk.start_with?("caf"), "ASCII prefix must survive scrub"
    assert_equal Encoding::UTF_8, buf.consume(asg.id).encoding
  ensure
    reader&.close
    writer&.close unless writer.nil? || writer.closed?
  end

  test "drain re-arms pipe-pane on every tick so a broken forwarder self-heals" do
    Current.user = users(:one)
    asg = SwarmAssignment.create!(swarm_mission: swarm_missions(:alpha),
                                  agent_profile: agent_profiles(:backend),
                                  task: "T")

    # An empty non-blocking read raises EOFError on a closed pipe and
    # IO::WaitReadable on an open one — either branches before the loop
    # can record progress. Write a single byte so the first read returns
    # successfully, the loop hits the `bytesize < 64KiB` break, and the
    # ensure_pipe call before the mutex is the only thing under test.
    reader, writer = IO.pipe
    reader.binmode
    writer.binmode
    writer.write("x")

    buf = Swarm::OutputBuffer.new
    buf.instance_variable_get(:@fifos)[asg.id] = reader

    calls = []
    with_singleton_method(SwarmChannel, :broadcast_to, ->(_t, _p) { nil }) do
      with_singleton_method(Swarm::TmuxBridge, :ensure_pipe, ->(a) {
        calls << a.id
        { ok: true }
      }) do
        buf.drain(asg)
        buf.drain(asg)
      end
    end

    assert_equal [ asg.id, asg.id ], calls,
                 "every drain must call ensure_pipe so a forwarder that died between ticks gets re-attached"
  ensure
    reader&.close
    writer&.close unless writer.nil? || writer.closed?
  end

  test "drain swallows supervisor errors so a transient blip doesn't crash the orchestrator tick" do
    Current.user = users(:one)
    asg = SwarmAssignment.create!(swarm_mission: swarm_missions(:alpha),
                                  agent_profile: agent_profiles(:backend),
                                  task: "T")

    reader, writer = IO.pipe
    reader.binmode
    writer.binmode
    writer.write("hello".b)
    writer.close

    buf = Swarm::OutputBuffer.new
    buf.instance_variable_get(:@fifos)[asg.id] = reader

    with_singleton_method(SwarmChannel, :broadcast_to, ->(_t, _p) { nil }) do
      with_singleton_method(Swarm::TmuxBridge, :ensure_pipe, ->(_a) {
        raise AgentsSupervisor::SupervisorError, "supervisor closed connection"
      }) do
        assert_nothing_raised { buf.drain(asg) }
      end
    end

    # Drain still consumed the pre-seeded bytes — ensure_pipe failure must
    # not abort the read.
    assert_equal "hello", buf.consume(asg.id)
  ensure
    reader&.close
  end
end
