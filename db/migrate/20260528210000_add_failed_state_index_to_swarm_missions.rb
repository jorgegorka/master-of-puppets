class AddFailedStateIndexToSwarmMissions < ActiveRecord::Migration[8.1]
  # The :failed mission state (enum value 8) needs no new column — `state`
  # is already an integer. This migration exists only to bump the schema
  # version so the new enum value is part of a recorded migration history;
  # the index that backs least-recently-advanced ordering in the
  # orchestrator is added here as well.
  def change
    add_index :swarm_missions, [ :state, :updated_at ],
              name: "index_swarm_missions_on_state_and_updated_at"
  end
end
