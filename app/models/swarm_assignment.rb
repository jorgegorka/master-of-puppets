class SwarmAssignment < ApplicationRecord
  include Eventable
  include Dispatchable

  belongs_to :swarm_mission, inverse_of: :assignments
  belongs_to :agent_profile
  belongs_to :chat_session, optional: true
  has_many :checkpoints, class_name: "SwarmCheckpoint",
                         foreign_key: :swarm_assignment_id,
                         dependent: :destroy

  enum :state, { pending: 0, dispatched: 1, running: 2, completed: 3,
                 failed: 4, blocked: 5, cancelled: 6 }

  # Column order rendered by the swarm kanban board. Subset of the state
  # enum — failed/cancelled don't get columns; resolved-but-failed work
  # surfaces via the mission detail page instead.
  COLUMNS = %w[pending dispatched running blocked completed].freeze

  # Defence against prompt injection: an LLM-emitted `task` description must
  # never contain the same sentinels the orchestrator uses to delimit worker
  # checkpoints, or `SwarmCheckpoint.parse` will treat the task body as a
  # bogus checkpoint and either no-op or worse, complete the assignment.
  CHECKPOINT_SENTINELS_RE = /===(?:HERMES CHECKPOINT|END CHECKPOINT)===/

  before_validation :strip_checkpoint_sentinels

  validates :task, presence: true

  scope :pending_state, -> { where(state: :pending) }
  scope :ready, -> {
    pending_completed_ids = where(state: :completed).pluck(:id).to_set
    pending_state.select do |a|
      Array(a.depends_on).all? { |id| pending_completed_ids.include?(id) }
    end
  }
  scope :live, -> { where(state: %i[dispatched running blocked]) }
  scope :resolved, -> { where(state: %i[completed failed cancelled]) }
  scope :unresolved, -> { where.not(state: %i[completed failed cancelled]) }

  private
    def strip_checkpoint_sentinels
      return if task.blank?
      return unless task.match?(CHECKPOINT_SENTINELS_RE)
      self.task = task.gsub(CHECKPOINT_SENTINELS_RE, "").squeeze(" ").strip
    end
end
