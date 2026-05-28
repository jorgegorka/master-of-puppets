class Project < ApplicationRecord
  include Eventable

  belongs_to :user, default: -> { Current.user }

  has_many :chat_sessions,     dependent: :restrict_with_error
  has_many :scheduled_jobs,    dependent: :restrict_with_error
  has_many :swarm_missions,    dependent: :restrict_with_error
  has_many :terminal_sessions, dependent: :restrict_with_error

  before_validation :derive_slug

  validates :name, presence: true
  validates :slug, presence: true,
                   uniqueness: { scope: :user_id },
                   format: { with: /\A[a-z0-9][a-z0-9_-]{0,63}\z/ }
  validates :working_directory, presence: true
  validate  :working_directory_is_an_existing_directory
  validate  :only_one_default_per_user

  scope :recent,    -> { order(created_at: :desc) }
  scope :for_user,  ->(u) { where(user: u) }
  scope :defaulted, -> { where(default: true) }

  private
    def derive_slug
      return if slug.present?
      return if name.blank?

      candidate = name.to_s.downcase.gsub(/[^a-z0-9]+/, "-").gsub(/-+/, "-").gsub(/\A-|-\z/, "")
      candidate = candidate[0, 64]
      self.slug = candidate.presence
    end

    def working_directory_is_an_existing_directory
      return if working_directory.blank?

      raw = working_directory.to_s
      if raw.include?("\0")
        errors.add(:working_directory, "is invalid")
        return
      end
      unless Pathname.new(raw).absolute?
        errors.add(:working_directory, "must be an absolute path")
        return
      end
      unless File.directory?(raw)
        errors.add(:working_directory, "is not an existing directory")
        return
      end
      unless within_workspace?(raw)
        errors.add(:working_directory, "must be inside the workspace (#{mop_home})")
      end
    end

    # Containment guard: the working_directory must resolve (via realpath, so
    # symlinks can't smuggle the path back out) to the workspace root itself or
    # a directory beneath it. This is what keeps `run_shell` and the tmux
    # bridges sandboxed inside ${MOP_HOME} — a project pointing anywhere on the
    # host filesystem would be a sandbox escape.
    def within_workspace?(raw)
      base   = Pathname.new(mop_home).realpath.to_s
      target = Pathname.new(raw).realpath.to_s
      target == base || target.start_with?(base + File::SEPARATOR)
    rescue Errno::ENOENT
      # realpath raises if the workspace root or target vanished out from under
      # us; treat an unresolvable path as out-of-bounds rather than allowing it.
      false
    end

    def mop_home
      Rails.application.config.x.mop_home.to_s
    end

    # The partial unique index in SQLite enforces this at the DB level, but
    # surfacing it as a validation error gives a nicer message and avoids
    # an `ActiveRecord::RecordNotUnique` surfacing to controllers.
    def only_one_default_per_user
      return unless default? && user_id.present?

      existing = Project.where(user_id: user_id, default: true)
      existing = existing.where.not(id: id) if persisted?
      errors.add(:default, "is already set on another project") if existing.exists?
    end
end
