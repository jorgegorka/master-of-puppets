class AddProjectIdToRuntimeEntities < ActiveRecord::Migration[8.1]
  TABLES = %i[chat_sessions scheduled_jobs swarm_missions terminal_sessions].freeze

  def change
    TABLES.each do |table|
      add_reference table, :project, foreign_key: true, null: true, index: true
    end
  end
end
