class BackfillProjectIds < ActiveRecord::Migration[8.1]
  RUNTIME_TABLES = %i[chat_sessions scheduled_jobs swarm_missions terminal_sessions].freeze

  # Lightweight model classes so the backfill survives even if the live
  # `Project` / `User` classes change shape later. We deliberately avoid
  # depending on `Eventable`, the `belongs_to :user` lambda default, etc.
  class MigrationProject < ActiveRecord::Base
    self.table_name = "projects"
  end

  class MigrationUser < ActiveRecord::Base
    self.table_name = "users"
  end

  def up
    default_name = Rails.root.basename.to_s
    default_wd   = Rails.root.to_s
    default_slug = default_name.downcase.gsub(/[^a-z0-9]+/, "-").gsub(/-+/, "-").gsub(/\A-|-\z/, "")

    project_per_user = {}

    MigrationUser.find_each do |user|
      existing_default = MigrationProject.where(user_id: user.id, default: true).first

      project = existing_default || MigrationProject.create!(
        user_id:           user.id,
        name:              default_name,
        slug:              unique_slug_for(user.id, default_slug),
        working_directory: default_wd,
        default:           true,
        created_at:        Time.current,
        updated_at:        Time.current
      )
      project_per_user[user.id] = project.id
    end

    return if project_per_user.empty?

    RUNTIME_TABLES.each do |table|
      next unless column_exists?(table, :project_id) && column_exists?(table, :user_id)

      project_per_user.each do |user_id, project_id|
        execute <<~SQL
          UPDATE #{quote_table_name(table)}
          SET project_id = #{quote(project_id)}
          WHERE user_id = #{quote(user_id)} AND project_id IS NULL
        SQL
      end
    end
  end

  def down
    # No-op: dropping the default Project we created would orphan the
    # runtime records that now reference it. The follow-up
    # EnforceProjectIdPresence migration manages its own null-able
    # rollback; this one leaves Projects in place.
  end

  private
    # If the obvious slug collides (e.g. someone manually named a project
    # the same thing before this migration ran), append a numeric suffix
    # until we find a free one. The unique index enforces per-user
    # uniqueness; this just generates a value that won't collide.
    def unique_slug_for(user_id, base_slug)
      candidate = base_slug
      suffix = 1
      while MigrationProject.where(user_id: user_id, slug: candidate).exists?
        suffix += 1
        candidate = "#{base_slug}-#{suffix}"
      end
      candidate
    end
end
