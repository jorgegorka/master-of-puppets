class AddTranscriptToSwarmAssignments < ActiveRecord::Migration[8.1]
  def change
    add_column :swarm_assignments, :transcript, :text, null: false, default: ""
  end
end
