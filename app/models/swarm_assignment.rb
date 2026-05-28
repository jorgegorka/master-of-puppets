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

  # The transcript is a last-N window, not a complete history — it backs
  # the assignment-detail UI so an operator reloading the page after a
  # broadcast drop can still see what the worker was doing. 256 KiB covers
  # several minutes of dense Ink output without ever turning the
  # swarm_assignments row into a multi-megabyte storage outlier.
  MAX_TRANSCRIPT_BYTES = 256 * 1024

  # Stuck-worker detection threshold. With orchestrator ticks at 30s and
  # `append_transcript!` bumping updated_at on every non-empty drain, a
  # healthy worker keeps this fresh well inside 5 min — silence past that
  # point means either claude is wedged, the pipe-pane died and ensure_pipe
  # didn't recover it, or the worker is genuinely idle waiting for input
  # without having emitted a checkpoint. All three need operator eyes.
  STALE_THRESHOLD = 5.minutes

  before_validation :strip_checkpoint_sentinels

  validates :task, presence: true

  scope :pending_state, -> { where(state: :pending) }
  scope :live, -> { where(state: %i[dispatched running blocked]) }
  scope :resolved, -> { where(state: %i[completed failed cancelled]) }
  scope :unresolved, -> { where.not(state: %i[completed failed cancelled]) }

  # Pending assignments whose every dependency is already completed.
  #
  # Not a SQL scope: `depends_on` is a JSON array of assignment ids, so the
  # all-deps-satisfied check has to run in Ruby. It IS, however, scoped to
  # the current relation — `mission.assignments.ready` only ever plucks the
  # completed ids belonging to that mission, never the whole table. Returns
  # an Array, so callers must not chain further relation methods onto it.
  def self.ready
    completed_ids = completed.pluck(:id).to_set
    pending_state.select do |asg|
      Array(asg.depends_on).all? { |id| completed_ids.include?(id) }
    end
  end

  def append_transcript!(text)
    return if text.to_s.empty?
    combined = transcript.to_s + text.to_s
    if combined.bytesize > MAX_TRANSCRIPT_BYTES
      overflow = combined.bytesize - MAX_TRANSCRIPT_BYTES
      # byteslice can land inside a multi-byte UTF-8 sequence; scrub
      # replaces any dangling fragment with U+FFFD so the column never
      # holds an invalid-UTF-8 string that downstream JSON encoders reject.
      combined = combined.byteslice(overflow, MAX_TRANSCRIPT_BYTES).to_s
      combined.force_encoding(Encoding::UTF_8).scrub!
    end
    # update_columns: skip dirty tracking, validations, and callbacks. The
    # orchestrator hot-path runs this for every live assignment on every
    # tick; touching updated_at manually keeps the UI's "last activity"
    # signal accurate without paying for ActiveRecord's full write cycle.
    update_columns(transcript: combined, updated_at: Time.current)
  end

  private
    def strip_checkpoint_sentinels
      return if task.blank?
      return unless task.match?(CHECKPOINT_SENTINELS_RE)
      self.task = task.gsub(CHECKPOINT_SENTINELS_RE, "").squeeze(" ").strip
    end
end
