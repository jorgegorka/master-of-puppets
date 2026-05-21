class Dashboard::Show
  RECENT_RUNS_LIMIT   = 10
  RECENT_MISSIONS_LIMIT = 8
  INCIDENTS_LIMIT     = 20
  LIVE_LIMIT          = 12

  attr_reader :user

  def initialize(user)
    @user = user
  end

  def empty?
    live_assignments.empty? &&
      recent_runs.empty? &&
      recent_missions.empty? &&
      agents.empty?
  end

  def rollup
    @rollup ||= Dashboard::Rollup.new(scope: messages_scope)
  end

  def incidents
    @incidents ||= Event.incidents_for(user).limit(INCIDENTS_LIMIT)
  end

  def recent_runs
    @recent_runs ||= JobRun.eager_load(:scheduled_job)
                           .where(scheduled_jobs: { user_id: user.id })
                           .recent
                           .limit(RECENT_RUNS_LIMIT)
  end

  def mcp_servers
    @mcp_servers ||= user.mcp_servers.order(:name)
  end

  def live_assignments
    @live_assignments ||= SwarmAssignment
      .live
      .joins(:swarm_mission)
      .merge(SwarmMission.for_user(user))
      .includes(:swarm_mission, :agent_profile)
      .order(updated_at: :desc)
      .limit(LIVE_LIMIT)
  end

  def active_missions
    @active_missions ||= SwarmMission
      .active
      .for_user(user)
      .order(updated_at: :desc)
  end

  def recent_missions
    @recent_missions ||= SwarmMission
      .for_user(user)
      .where(state: %i[complete cancelled planning_failed])
      .order(updated_at: :desc)
      .limit(RECENT_MISSIONS_LIMIT)
  end

  def agents
    @agents ||= AgentProfile.rostered
  end

  def online_agent_count
    @online_agent_count ||= AgentProfile.enabled.where(status: :online).count
  end

  def total_agent_count
    @total_agent_count ||= AgentProfile.enabled.count
  end

  # Aggregated activity feed: recent missions, runs, incidents. Each entry
  # is a small struct so the view treats them uniformly.
  def activity
    @activity ||= begin
      entries = []

      recent_missions.each do |m|
        entries << ActivityEntry.new(
          kind: :mission, at: m.updated_at, state: m.state,
          title: m.title, subtitle: m.goal.to_s.truncate(120),
          url: SwarmMissionRoute.path(m)
        )
      end

      recent_runs.each do |r|
        entries << ActivityEntry.new(
          kind: :job, at: r.created_at, state: r.status,
          title: r.scheduled_job.name,
          subtitle: "#{r.duration_seconds}s · $#{r.cost_usd}",
          url: ScheduledJobRunRoute.path(r)
        )
      end

      entries.sort_by { |e| e.at.to_f }.reverse.first(20)
    end
  end

  ActivityEntry = Struct.new(:kind, :at, :state, :title, :subtitle, :url, keyword_init: true)

  # Tiny helpers wrapped so the view doesn't need to know route helper names.
  module SwarmMissionRoute
    def self.path(m)
      Rails.application.routes.url_helpers.swarm_mission_path(m)
    end
  end

  module ScheduledJobRunRoute
    def self.path(r)
      Rails.application.routes.url_helpers.scheduled_job_run_path(r.scheduled_job, r)
    end
  end

  private
    def messages_scope
      Message.joins(:chat_session).where(chat_sessions: { user_id: user.id })
    end
end
