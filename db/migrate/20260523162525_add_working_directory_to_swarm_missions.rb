class AddWorkingDirectoryToSwarmMissions < ActiveRecord::Migration[8.1]
  def change
    add_column :swarm_missions, :working_directory, :string
  end
end
