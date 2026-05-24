class EnforceProjectIdPresence < ActiveRecord::Migration[8.1]
  TABLES = %i[chat_sessions scheduled_jobs swarm_missions terminal_sessions].freeze

  def up
    TABLES.each { |t| change_column_null t, :project_id, false }
  end

  def down
    TABLES.each { |t| change_column_null t, :project_id, true }
  end
end
