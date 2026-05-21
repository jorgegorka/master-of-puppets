module ApplicationHelper
  # Mark the link active when the current request lives inside one of the
  # given controller-path prefixes (e.g. "chat_sessions", "messages").
  def nav_link_class(*prefixes)
    active = prefixes.any? { |p| controller_path.start_with?(p.to_s) }
    active ? "navbar__link navbar__link--active" : "navbar__link"
  end

  # Live counters fed into the navbar's operational ticker. Computed cheaply
  # per request; failures degrade to zero so a stale subsystem can't blank
  # the chrome.
  def operational_stats
    @operational_stats ||= begin
      user = Current.user
      return EMPTY_STATS unless user

      {
        missions_active: SwarmMission.active.for_user(user).count,
        agents_running:  SwarmAssignment.live
                                        .joins(:swarm_mission)
                                        .merge(SwarmMission.for_user(user))
                                        .count,
        jobs_scheduled:  ScheduledJob.where(user: user).count,
        spend_today:     Message.joins(:chat_session)
                                .where(chat_sessions: { user_id: user.id })
                                .where(created_at: Time.current.all_day)
                                .sum(:cost_usd)
                                .to_f
      }
    rescue StandardError
      EMPTY_STATS
    end
  end

  EMPTY_STATS = {
    missions_active: 0,
    agents_running:  0,
    jobs_scheduled:  0,
    spend_today:     0.0
  }.freeze

  # Formats today's spend with consistent precision so the ticker doesn't
  # jitter between $0 and $0.0124 widths.
  def format_spend(amount)
    "$#{format('%.4f', amount.to_f)}"
  end

  # Inline SVG marionette-cross brand mark. A horizontal control bar with
  # three strings of varied length terminating in puppet endpoints. Reads at
  # 16px on a tab; reads at 32px in the navbar.
  def brand_mark(size: "1.4em")
    raw <<~SVG
      <svg class="brand-mark" viewBox="0 0 24 24" fill="none" aria-hidden="true"
           style="inline-size: #{size}; block-size: #{size};">
        <line x1="3.5" y1="6" x2="20.5" y2="6"
              stroke="currentColor" stroke-width="1.6" stroke-linecap="round" />
        <line x1="6" y1="6.5" x2="6" y2="14"
              stroke="currentColor" stroke-width="1.4" stroke-linecap="round" />
        <circle cx="6" cy="15.8" r="1.35" fill="currentColor" />
        <line x1="12" y1="6.5" x2="12" y2="18"
              stroke="currentColor" stroke-width="1.4" stroke-linecap="round" />
        <circle cx="12" cy="19.8" r="1.45" fill="currentColor" />
        <line x1="18" y1="6.5" x2="18" y2="12"
              stroke="currentColor" stroke-width="1.4" stroke-linecap="round" />
        <circle cx="18" cy="13.8" r="1.35" fill="currentColor" />
      </svg>
    SVG
  end
end
