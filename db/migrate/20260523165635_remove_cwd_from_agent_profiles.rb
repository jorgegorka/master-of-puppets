class RemoveCwdFromAgentProfiles < ActiveRecord::Migration[8.1]
  def up
    remove_column :agent_profiles, :cwd
  end

  def down
    add_column :agent_profiles, :cwd, :string, null: false, default: "."
  end
end
