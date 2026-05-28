class ScheduledJob < ApplicationRecord
  include Eventable
  include HasProject
  include ScheduledJob::Pausable
  include ScheduledJob::Runnable

  belongs_to :user, default: -> { Current.user }
  has_many :runs, class_name: "JobRun", inverse_of: :scheduled_job, dependent: :destroy

  validates :name, :cron, :prompt, :model, :provider, presence: true
  validates :name, uniqueness: { scope: :user_id }
  validate :cron_expression_parses

  before_validation :default_skill_slugs
  before_validation :default_next_run_at, on: :create

  scope :due, ->(now = Time.current) { where.not(next_run_at: nil).where(next_run_at: ..now) }

  class << self
    def run_all_due(now: Time.current)
      active.due(now).find_each do |job|
        job.run_later if job.claim_for_run!(now: now)
      end
    end
  end

  # Optimistically lease the row for a single run by pushing `next_run_at`
  # forward to the next cron tick *before* the (multi-minute) LLM turn starts.
  # `scheduler_tick` is concurrency-1, but that only serializes ticks — it does
  # not span the work window, so without this a follow-up tick fired while the
  # previous run is still streaming would re-select the same still-due row and
  # enqueue a duplicate RunnerJob.
  #
  # The UPDATE is guarded on the snapshot we just read (`next_run_at: snapshot`),
  # so two racing ticks can't both claim the same row — exactly one wins and
  # gets `true`, the loser sees 0 rows affected and gets `false`. Idempotent and
  # safe if the run later fails: `run_now`'s `advance_schedule` recomputes
  # `next_run_at` from its own clock and the stale-run sweeper reclaims a row
  # whose worker died mid-turn.
  def claim_for_run!(now: Time.current)
    snapshot = next_run_at
    return false if snapshot.nil?

    claimed = self.class.where(id: id, next_run_at: snapshot)
                  .update_all(next_run_at: compute_next_run_at(from: now))
    if claimed.positive?
      reload
      true
    else
      false
    end
  end

  def cron_parser
    ScheduledJob::Cron.new(cron) if cron.present?
  rescue ScheduledJob::Cron::Invalid, ScheduledJob::Cron::TooFrequent
    nil
  end

  def compute_next_run_at(from: Time.current)
    cron_parser&.next_run_at(from: from)
  end

  private
    def default_skill_slugs
      self.skill_slugs ||= []
    end

    def default_next_run_at
      if next_run_at.blank?
        self.next_run_at = compute_next_run_at
      end
    end

    def cron_expression_parses
      if cron.present?
        ScheduledJob::Cron.new(cron)
      end
    rescue ScheduledJob::Cron::Invalid, ScheduledJob::Cron::TooFrequent => e
      errors.add(:cron, e.message)
    end
end
