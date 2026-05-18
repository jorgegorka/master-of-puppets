# SwarmEvent is high-frequency telemetry — distinct from the polymorphic
# audit `Event` table populated by Eventable. Different table, different
# retention (sweeper lands in Phase 6 hardening). Do NOT include Eventable.
class SwarmEvent < ApplicationRecord
  belongs_to :swarm_mission
  belongs_to :swarm_assignment, optional: true

  RETENTION_DAYS = 30

  scope :recent,         -> { order(occurred_at: :desc) }
  scope :since,          ->(t) { where("occurred_at >= ?", t).recent }
  scope :for_assignment, ->(a) { where(swarm_assignment_id: a.id) }
  scope :of_kind,        ->(*k) { where(kind: k) }

  # Append-only helper: do NOT use `Event` — this is telemetry, not audit.
  def self.log!(mission:, assignment: nil, kind:, message: nil, data: {}, occurred_at: Time.current)
    create!(swarm_mission: mission, swarm_assignment: assignment,
            kind: kind.to_s, message: message, data: data, occurred_at: occurred_at)
  end

  # Recurring sweeper: drops telemetry rows older than RETENTION_DAYS, but
  # ONLY for missions that have terminally resolved (:complete or :cancelled).
  # Active missions keep their full event trail so the live UI doesn't lose
  # context mid-run. Mirrors `Event.prune!`.
  def self.prune!
    cutoff       = RETENTION_DAYS.days.ago
    resolved_ids = SwarmMission.where(state: %i[complete cancelled]).select(:id)
    # Single DELETE — atomic at the statement level, no transaction needed.
    where("occurred_at < ?", cutoff).where(swarm_mission_id: resolved_ids).delete_all
  end
end
