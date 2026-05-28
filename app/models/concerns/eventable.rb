module Eventable
  extend ActiveSupport::Concern

  included do
    has_many :events, as: :eventable, dependent: :destroy
  end

  def track_event(action, creator: nil, **particulars)
    if should_track_event?
      events.create!(
        action: "#{eventable_prefix}_#{action}",
        creator: creator || event_creator,
        particulars: particulars,
        ip: Current.ip_address,
        user_agent: Current.user_agent,
        occurred_at: Time.current
      )
    end
  end

  def event_was_created(event)
    # Override hook
  end

  private
    # Default audit creator: the acting user from Current, falling back to the
    # eventable's own owner when Current.user is unset. Background jobs
    # (AdvanceJob / RunnerJob / OrchestratorLoopJob) run with no Current.user,
    # so without this fallback those audit rows would land with creator_id =
    # NULL. `try(:user)` keeps user-less eventables (e.g. global Skills) at nil
    # rather than raising.
    def event_creator
      Current.user || try(:user)
    end

    def should_track_event?
      true
    end

    def eventable_prefix
      self.class.name.demodulize.underscore
    end
end
