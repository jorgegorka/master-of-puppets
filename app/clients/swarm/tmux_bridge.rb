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

    def self.send_keys(assignment, data)
      AgentsSupervisor::Client.call("swarm.send_keys", { assignment_id: assignment.id, data: data })
    end

    def self.close_worker(assignment)
      AgentsSupervisor::Client.call("swarm.close_worker", { assignment_id: assignment.id })
    end

    def self.fifo_path(assignment)
      Rails.root.join("tmp/sockets/swarm-#{assignment.id}.fifo")
    end
  end
end
