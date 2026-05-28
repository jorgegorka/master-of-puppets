module Swarm
  # In-process per-assignment FIFO-drain buffer. Thread-safe; one instance
  # per Puma+SolidQueue worker. Held by Swarm::OrchestratorLoopJob between
  # ticks to avoid re-opening the FIFO every cycle.
  class OutputBuffer
    MAX_BUFFER_BYTES = 4 * 1024 * 1024

    def self.singleton
      @singleton ||= new
    end

    def initialize
      @mutex   = Mutex.new
      @buffers = Hash.new { |h, k| h[k] = String.new(encoding: Encoding::UTF_8) }
      @fifos   = {}
    end

    def drain(assignment)
      # Re-arm pipe-pane → FIFO before each drain. The forwarder dies whenever
      # the previous Rails-side FIFO fd was closed (Puma restart, explicit
      # `close`), and there is no other code path that would notice — the
      # pane stays alive and the orchestrator would silently see empty
      # FIFOs forever. `-o` makes this a no-op when the pipe is up.
      ensure_pipe(assignment)
      @mutex.synchronize do
        fifo = (@fifos[assignment.id] ||= File.open(Swarm::TmuxBridge.fifo_path(assignment), "r+"))
        loop do
          chunk = fifo.read_nonblock(64 * 1024)
          # read_nonblock returns ASCII-8BIT (binary). Mark as UTF-8 — Claude
          # Code emits UTF-8 — and scrub! to replace any byte fragments left
          # dangling by a chunk boundary that bisected a multi-byte codepoint.
          # Without this, ActionCable broadcasts BINARY-tagged strings that
          # json 2.19+ warns about and json 3.0 will reject.
          chunk.force_encoding(Encoding::UTF_8).scrub!
          @buffers[assignment.id] << chunk
          SwarmChannel.broadcast_to(assignment.swarm_mission,
                                    { type: "worker_output", assignment_id: assignment.id, chunk: chunk })
          break if chunk.bytesize < 64 * 1024
        end
      rescue IO::WaitReadable, Errno::EAGAIN
        # No more data right now.
      rescue Errno::ENOENT
        # FIFO not yet created (supervisor hasn't dispatched).
      ensure
        enforce_cap(assignment.id)
      end
    end

    def consume(assignment_id)
      @mutex.synchronize do
        out = @buffers[assignment_id].dup
        @buffers[assignment_id].clear
        out
      end
    end

    def close(assignment_id)
      @mutex.synchronize do
        @fifos.delete(assignment_id)&.close rescue nil
        @buffers.delete(assignment_id)
      end
    end

    private
      # A transient supervisor blip (socket closed mid-call, line too long,
      # missing tmux session for an assignment we're racing with `close!`)
      # must not crash the orchestrator tick — the worst case for a missed
      # ensure_pipe is one tick of empty drain, recovered on the next pass.
      def ensure_pipe(assignment)
        Swarm::TmuxBridge.ensure_pipe(assignment)
      rescue AgentsSupervisor::SupervisorError, Errno::ENOENT, Errno::ECONNREFUSED => e
        Rails.logger.warn("[Swarm::OutputBuffer] ensure_pipe failed for assignment=#{assignment.id}: #{e.class}: #{e.message}")
      end

      def enforce_cap(id)
        buf = @buffers[id]
        if buf.bytesize > MAX_BUFFER_BYTES
          overflow = buf.bytesize - MAX_BUFFER_BYTES
          @buffers[id] = buf.byteslice(overflow, MAX_BUFFER_BYTES).to_s
        end
      end
  end
end
