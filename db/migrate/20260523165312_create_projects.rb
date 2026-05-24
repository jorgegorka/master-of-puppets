class CreateProjects < ActiveRecord::Migration[8.1]
  def change
    create_table :projects do |t|
      t.string  :name,              null: false
      t.string  :slug,              null: false
      t.string  :working_directory, null: false
      t.references :user, null: false, foreign_key: true
      t.boolean :default, null: false, default: false
      t.timestamps
    end

    add_index :projects, [ :user_id, :slug ], unique: true
    # At most one default project per user. Partial unique index — the
    # filtered form means non-default rows don't compete for the slot.
    add_index :projects, :user_id,
              unique: true,
              where:  "\"default\" = 1",
              name:   "index_projects_on_user_id_when_default"
  end
end
