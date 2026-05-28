module AgentsSupervisor
  # Raised by AgentsSupervisor::Client when the supervisor socket closes
  # unexpectedly or returns a JSON-RPC `error` envelope. Kept in its own
  # file so Zeitwerk can autoload the constant without first loading
  # AgentsSupervisor::Client — call sites (Swarm::OutputBuffer's drain
  # rescue, the orchestrator's pane-recovery rescue) reference the error
  # class without otherwise needing the client.
  class SupervisorError < StandardError; end
end
