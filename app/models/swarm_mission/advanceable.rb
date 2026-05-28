module SwarmMission::Advanceable
  extend ActiveSupport::Concern

  class_methods do
    def advance_all_active
      SwarmMission.active.each(&:advance!)
    end
  end

  def advance!
    return if planning? || resolved_terminally?

    assignments.live.find_each do |asg|
      process_assignment(asg)
    end

    flag_stale_assignments!
    transition_after_assignments
  end

  private
    def resolved_terminally?
      complete? || cancelled?
    end

    def process_assignment(asg)
      Swarm::OutputBuffer.singleton.drain(asg)
      text = Swarm::OutputBuffer.singleton.consume(asg.id)

      if text.empty?
        recover_from_pane!(asg) if pane_recovery_eligible?(asg)
        return
      end

      asg.mark_running! if asg.dispatched?
      # Persist the drained chunk so a UI reload after a SwarmChannel
      # broadcast drop still shows recent worker activity. Append before
      # checkpoint parsing — if `apply_stanza` blocks/completes the
      # assignment, the operator still has the leading-up context visible.
      asg.append_transcript!(text)
      SwarmCheckpoint.parse(text).each { |stanza| apply_stanza(asg, stanza) }
    end

    # Pane-scrollback fallback is gated on the same threshold as the stale-
    # event flag: if the FIFO has gone quiet long enough to flag the worker
    # as wedged, it's also long enough that any missed checkpoints belong in
    # the recovery path, not in the hot drain loop.
    def pane_recovery_eligible?(asg)
      (asg.dispatched? || asg.running?) && asg.updated_at < SwarmAssignment::STALE_THRESHOLD.ago
    end

    # When the FIFO has gone silent (pipe-pane forwarder died across a Rails
    # restart, supervisor crash, or other consumer-side close), the worker's
    # output is still in the tmux pane's scrollback even though it never
    # reached the orchestrator. Snapshot the pane, parse any checkpoints we
    # haven't applied yet (dedup by the canonical raw text), and run them
    # through the normal apply_stanza pipeline. Idempotent on repeated
    # invocations — already-applied stanzas are filtered out before write.
    def recover_from_pane!(asg)
      text = Swarm::TmuxBridge.capture(asg)
      return if text.blank?

      stanzas = SwarmCheckpoint.parse(text)
      return if stanzas.empty?

      already_applied = asg.checkpoints.where(raw: stanzas.map { |s| s[:raw] }).pluck(:raw).to_set
      new_stanzas = stanzas.reject { |s| already_applied.include?(s[:raw]) }
      return if new_stanzas.empty?

      asg.mark_running! if asg.dispatched?
      # Only seed the transcript when it's truly empty — a partial FIFO drain
      # earlier in the worker's life may have left a leading chunk we don't
      # want to clobber with a full pane re-dump. The pane snapshot lives in
      # the SwarmCheckpoint#raw column either way, so the audit trail is
      # complete even when we skip the transcript backfill.
      asg.append_transcript!(text) if asg.transcript.to_s.empty?
      new_stanzas.each { |stanza| apply_stanza(asg, stanza) }

      SwarmEvent.log!(mission: self, assignment: asg, kind: "scrollback_recovered",
                      message: "Recovered #{new_stanzas.size} checkpoint(s) from tmux pane",
                      data: { count: new_stanzas.size })
    rescue AgentsSupervisor::SupervisorError, Errno::ENOENT, Errno::ECONNREFUSED => e
      # Capture is best-effort: a transient supervisor blip must not crash the
      # orchestrator tick. We'll try again on the next pass.
      Rails.logger.warn("[SwarmMission::Advanceable] pane recovery failed for assignment=#{asg.id}: #{e.class}: #{e.message}")
    end

    # The kickoff template asks the worker for a one-token state_label without
    # mandating a specific vocabulary, and real workers drift between "done",
    # "complete", "completed", etc. Treat the obvious finished-work synonyms
    # as equivalent so a stanza like `state_label: complete` doesn't leave
    # the assignment stuck in :running forever.
    COMPLETION_LABELS = %w[done complete completed finished].freeze

    def apply_stanza(asg, stanza)
      return if asg.resolved?

      asg.checkpoints.create!(
        state_label:   stanza[:state_label],
        runtime_state: stanza[:runtime_state],
        files_changed: stanza[:files_changed],
        commands_run:  stanza[:commands_run],
        result:        stanza[:result],
        blocker:       stanza[:blocker],
        next_action:   stanza[:next_action],
        raw:           stanza[:raw]
      )
      SwarmEvent.log!(mission: self, assignment: asg, kind: "checkpoint",
                      message: stanza[:state_label], data: stanza.except(:raw))

      if stanza[:blocker].present?
        asg.block!(reason: stanza[:blocker])
      elsif COMPLETION_LABELS.include?(stanza[:state_label]) || (stanza[:result].present? && stanza[:next_action].blank?)
        asg.complete!
      end
    end

    # Surface stuck workers as a single SwarmEvent per stale window. We
    # re-flag only when the assignment becomes stale *again* after fresh
    # activity (updated_at moves past the last flag), so the UI doesn't
    # see a duplicate warning every 30-second orchestrator tick. Blocked
    # assignments are excluded — those are awaiting operator input, which
    # is a different signal (and different UI affordance) than "wedged".
    def flag_stale_assignments!
      cutoff = SwarmAssignment::STALE_THRESHOLD.ago
      assignments.where(state: %i[dispatched running])
                 .where("updated_at < ?", cutoff)
                 .find_each do |asg|
        last_flag = SwarmEvent.for_assignment(asg).of_kind("stale").maximum(:occurred_at)
        next if last_flag && last_flag > asg.updated_at

        idle_minutes = ((Time.current - asg.updated_at) / 60).round
        SwarmEvent.log!(mission: self, assignment: asg, kind: "stale",
                        message: "No activity in ~#{idle_minutes} min",
                        data: { state: asg.state, last_activity_at: asg.updated_at,
                                idle_minutes: idle_minutes })
      end
    end

    def transition_after_assignments
      if assignments.where(state: %i[pending dispatched running blocked]).empty?
        if assignments.where(state: :failed).any?
          update!(state: :complete) # All-resolved-with-some-failures still terminal; UI surfaces failures
          track_event :completion_failed, count: assignments.where(state: :failed).count
        else
          update!(state: :complete)
          track_event :completed
        end
        SwarmEvent.log!(mission: self, kind: "completed", message: "All assignments resolved", data: {})
      elsif dispatching? && assignments.where(state: :dispatched).none?
        update!(state: :executing) if assignments.where(state: :running).any?
      elsif blocked? && assignments.where(state: :blocked).empty?
        # Symmetric recovery from block! — without this branch the mission
        # stays :blocked forever after the last assignment is unblocked.
        update!(state: :executing)
        track_event :resumed
        SwarmEvent.log!(mission: self, kind: "executing", message: "Mission resumed", data: {})
        SwarmAssignment.dispatch_ready(mission: self) if auto?
      elsif executing? && assignments.where(state: :blocked).empty?
        # Trigger ready dispatch if mode is :auto
        SwarmAssignment.dispatch_ready(mission: self) if auto?
      end
    end
end
