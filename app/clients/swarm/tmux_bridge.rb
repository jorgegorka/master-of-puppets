module Swarm
  # Rails-side facade over the supervisor's swarm.* JSON-RPC methods.
  # Workers spawn into the mission's working directory — a per-mission
  # path the operator chooses when filing the mission (defaulting to
  # the app's own root). Path comes from a validated model field, never
  # raw JSON-RPC params, so the supervisor's array-form Open3 +
  # Integer-coerced assignment_id remain the only chokepoints needed
  # for shell-metachar safety.
  class TmuxBridge
    DEFAULT_COLS = 120
    DEFAULT_ROWS = 40

    def self.spawn_worker(assignment)
      profile = assignment.agent_profile
      AgentsSupervisor::Client.call(
        "swarm.spawn_worker",
        {
          assignment_id: assignment.id,
          profile_slug:  profile.slug,
          cwd:           assignment.swarm_mission.effective_working_directory,
          provider:      profile.provider,
          model:         profile.model,
          cols:          DEFAULT_COLS,
          rows:          DEFAULT_ROWS
        }
      )
    end

    def self.send_keys(assignment, data, submit: false)
      AgentsSupervisor::Client.call(
        "swarm.send_keys",
        { assignment_id: assignment.id, data: data, submit: submit }
      )
    end

    # Idempotent re-arm of the pane → FIFO forwarder. Safe to call every
    # tick: tmux's `pipe-pane -o` is a no-op when a pipe is already active
    # and reopens it when (e.g.) a Puma restart killed the previous reader
    # and the upstream `cat` exited on SIGPIPE.
    def self.ensure_pipe(assignment)
      AgentsSupervisor::Client.call("swarm.ensure_pipe", { assignment_id: assignment.id })
    end

    # Snapshot the worker's pane scrollback. Used by the orchestrator as a
    # fallback when an assignment goes stale and the FIFO never delivered the
    # output (typically because pipe-pane's `cat` was killed by SIGPIPE during
    # a Rails restart and the supervisor's ensure_pipe re-armed the forwarder
    # only for subsequent writes). 5000 lines covers a multi-minute streak of
    # dense Claude Code output without exceeding tmux's default history-limit.
    def self.capture(assignment, lines: 5000)
      result = AgentsSupervisor::Client.call(
        "swarm.capture",
        { assignment_id: assignment.id, lines: lines }
      )
      result["text"] || result[:text] || ""
    end

    def self.close_worker(assignment)
      AgentsSupervisor::Client.call("swarm.close_worker", { assignment_id: assignment.id })
    end

    def self.fifo_path(assignment)
      Rails.root.join("tmp/sockets/swarm-#{assignment.id}.fifo")
    end
  end
end
