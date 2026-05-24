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
                 blocked: 4, complete: 5, cancelled: 6, planning_failed: 7 }
  enum :mode,  { auto: 0, manual: 1 }

  validates :title, presence: true
  validates :goal,  presence: true
  validate  :working_directory_is_an_existing_directory

  scope :active,    -> { where.not(state: %i[complete cancelled planning_failed]) }
  scope :recent,    -> { order(created_at: :desc) }
  scope :for_user,  ->(u) { where(user: u) }

  # The directory tmux drops every worker into. Explicit
  # `working_directory` on the mission acts as a per-mission override; the
  # normal case is the project's directory, which all missions in that
  # project inherit.
  def effective_working_directory
    working_directory.presence || project&.working_directory.presence || Rails.root.to_s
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
      end
    end
end
