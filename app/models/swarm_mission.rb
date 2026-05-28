class SwarmMission < ApplicationRecord
  include Eventable
  include HasProject
  include Cancellable
  include Decomposable
  include Advanceable

  belongs_to :user,       default: -> { Current.user }
  belongs_to :created_by, class_name: "User", default: -> { Current.user }

  has_many :assignments, class_name: "SwarmAssignment",
                         inverse_of: :swarm_mission,
                         dependent: :destroy
  has_many :swarm_events, dependent: :destroy

  enum :state, { planning: 0, dispatching: 1, executing: 2, reviewing: 3,
                 blocked: 4, complete: 5, cancelled: 6, planning_failed: 7,
                 failed: 8 }
  enum :mode,  { auto: 0, manual: 1 }

  # The set of states no orchestrator tick should ever advance past — a
  # mission here is done, one way or another. Used by both the `active`
  # scope and the in-lock re-check in Advanceable so the two never drift.
  TERMINAL_STATES = %i[complete cancelled planning_failed failed].freeze

  validates :title, presence: true
  validates :goal,  presence: true
  validate  :working_directory_is_an_existing_directory

  scope :active,             -> { where.not(state: TERMINAL_STATES) }
  scope :recent,             -> { order(created_at: :desc) }
  scope :least_recently_advanced, -> { order(updated_at: :asc) }
  scope :for_user,           ->(u) { where(user: u) }

  # The directory tmux drops every worker into. Explicit
  # `working_directory` on the mission acts as a per-mission override; the
  # normal case is the project's directory, which all missions in that
  # project inherit.
  def effective_working_directory
    working_directory.presence || project&.working_directory.presence || mop_home
  end

  def dispatch!
    return unless dispatching?

    transaction do
      update!(state: :executing)
      SwarmAssignment.dispatch_ready(mission: self)
      track_event :dispatched
    end
    SwarmEvent.log!(mission: self, kind: "executing", message: "Mission started", data: {})
  end

  def decomposition_prompt(profiles:, user: self.user)
    DecompositionPrompt.new(mission: self, profiles: profiles, user: user)
  end

  private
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

    # Same sandbox containment as Project#within_workspace? — a mission's
    # working_directory becomes the cwd of a `claude --dangerously-skip-permissions`
    # tmux worker, so it must resolve (via realpath, defeating symlink escapes)
    # to ${MOP_HOME} itself or a directory beneath it.
    def within_workspace?(raw)
      base   = Pathname.new(mop_home).realpath.to_s
      target = Pathname.new(raw).realpath.to_s
      target == base || target.start_with?(base + File::SEPARATOR)
    rescue Errno::ENOENT
      false
    end

    def mop_home
      Rails.application.config.x.mop_home.to_s
    end
end
