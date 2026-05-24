# Dev / CI seeds for Master of Puppets.
#
# Goal: after `bin/rails db:setup` (or `db:seed`, or `db:seed:replant` in CI),
# every screen of the app shows realistic data. Stays offline and idempotent —
# re-running must not fail or duplicate, and no live LLM calls happen here.

if Rails.env.production? && ENV["SEED_PROD"].blank?
  abort "Refusing to seed production. Re-run with SEED_PROD=1 if you really mean it."
end

puts "[seed] starting"

# --- 1. Workspace dirs + seed-skill disk copy --------------------------------
# WorkspaceBootstrap's initializer skips test env, so call it directly here so
# Skill.reload_from_disk below finds the SKILL.md files.
WorkspaceBootstrap.run(Rails.application.config.x.mop_home)

# --- 2. Users ----------------------------------------------------------------
SEED_PASSWORD = "111111111"

admin   = User.find_or_initialize_by(email: "admin@test.com")
member1 = User.find_or_initialize_by(email: "member1@test.com")
member2 = User.find_or_initialize_by(email: "member2@test.com")
# Assign the password on every run so changing SEED_PASSWORD propagates to
# already-seeded users without having to wipe the DB.
[ admin, member1, member2 ].each do |u|
  u.password = SEED_PASSWORD
  u.save!
end

# Vary themes so theme switcher demonstrably works.
admin.user_setting.update!(theme: "claude-official", accent: "indigo")
member1.user_setting.update!(theme: "claude-official", accent: "green")
member2.user_setting.update!(theme: "claude-official", accent: "violet")

# --- 2.5 Projects ------------------------------------------------------------
# User.after_create already seeds a default project per user pointing at
# Rails.root. Add a second project for the admin so the navbar switcher has
# something to switch to, and so the index page demonstrates the
# "multi-project" mental model out of the box. We anchor it on a directory
# under MOP_HOME (a) so the working_directory validation passes on a fresh
# install, (b) so seed-managed files don't leak into the operator's actual
# filesystem outside the workspace.
side_project_root = Pathname.new(Rails.application.config.x.mop_home).join("projects/sample-side-repo")
FileUtils.mkdir_p(side_project_root)
sample_readme = side_project_root.join("README.md")
sample_readme.write(<<~MD) unless sample_readme.exist?
  # Sample side repo

  This directory is a stand-in for "another codebase the admin user is
  juggling in parallel." Switch to the **Sample Side Repo** project in
  the navbar to see chats / missions / terminals routed through this
  working directory instead of the main app root.
MD

side_project = admin.projects.find_or_create_by!(slug: "sample-side-repo") do |p|
  p.name              = "Sample Side Repo"
  p.working_directory = side_project_root.to_s
  p.default           = false
end

# Re-stamp the working directory each seed run so a moved MOP_HOME (e.g.
# different developer's machine) keeps the path correct.
side_project.update!(working_directory: side_project_root.to_s) if side_project.working_directory != side_project_root.to_s

# --- 3. ProviderConfigs ------------------------------------------------------
# claude-cli is the new default for Claude-backed agents: it shells out to the
# `claude` Code CLI (subscription OAuth from ~/.claude/) instead of using an
# ANTHROPIC_API_KEY. Allowed tools and permission mode are configurable via
# the providers settings UI.
{
  "claude-cli" => {
    default_model:   "sonnet",
    enabled:         true,
    permission_mode: "acceptEdits",
    allowed_tools:   %w[Read Edit Write Bash Glob Grep]
  },
  "anthropic" => { base_url: "https://api.anthropic.com",  default_model: "claude-opus-4-7", enabled: false },
  "openai"    => { base_url: "https://api.openai.com",     default_model: "gpt-4o",          enabled: false },
  "ollama"    => { base_url: "http://localhost:11434",     default_model: "llama3",          enabled: false }
}.each do |provider, attrs|
  ProviderConfig.find_or_create_by!(provider: provider) do |p|
    p.assign_attributes(attrs)
  end
end

# --- 4. Agent profiles (loader already idempotent via body_digest) -----------
AgentProfile.refresh_from_yaml!

# --- 5. Skills (sync AR rows from ${MOP_HOME}/skills/**/SKILL.md) ------------
Skill.reload_from_disk

# --- 6. Agent profile ↔ skill associations -----------------------------------
# Wire skills to profiles by slug; resilient if a slug is missing.
profile_skill_map = {
  "backend"    => %w[filesystem code_review],
  "frontend"   => %w[filesystem code_review],
  "reviewer"   => %w[code_review summarize],
  "researcher" => %w[deep_research web_search summarize],
  "devops"     => %w[filesystem]
}
profile_skill_map.each do |profile_slug, skill_slugs|
  profile = AgentProfile.find_by(slug: profile_slug)
  next unless profile
  Skill.where(slug: skill_slugs).find_each do |skill|
    AgentProfileSkill.find_or_create_by!(agent_profile: profile, skill: skill)
  end
end

# --- 7. Per-user skill installs + enables ------------------------------------
# admin: install + enable everything.
# member1: half installed, half of those enabled.
# member2: nothing (empty-state demo).
Skill.find_each { |skill| skill.install_for(admin); skill.enable_for(admin) }

member1_skills = Skill.where(slug: %w[filesystem code_review summarize])
member1_skills.find_each { |skill| skill.install_for(member1) }
Skill.where(slug: %w[filesystem code_review]).find_each { |skill| skill.enable_for(member1) }

# --- 8. MCP servers + tools (admin only) -------------------------------------
linear = admin.mcp_servers.find_or_create_by!(slug: "linear") do |s|
  s.assign_attributes(
    name:           "Linear",
    transport_type: :http,
    url:            "https://mcp.linear.app",
    auth_type:      :bearer,
    tool_mode:      :all,
    status:         :reachable,
    last_checked_at: 5.minutes.ago
  )
end

{
  "linear_list_issues"  => "List issues in a Linear team.",
  "linear_create_issue" => "Create a new issue in Linear.",
  "linear_search"       => "Search issues by query string.",
  "linear_comment"      => "Add a comment to an existing issue."
}.each do |name, description|
  linear.tools.find_or_create_by!(name: name) do |t|
    t.description  = description
    t.input_schema = { "type" => "object", "properties" => { "input" => { "type" => "string" } } }
    t.discovered_at = 5.minutes.ago
  end
end

filesystem_mcp = admin.mcp_servers.find_or_create_by!(slug: "filesystem") do |s|
  s.assign_attributes(
    name:             "Filesystem MCP",
    transport_type:   :stdio,
    command_template: "/usr/local/bin/mcp-filesystem --root ${MOP_HOME}",
    auth_type:        :none,
    tool_mode:        :all,
    status:           :reachable,
    last_checked_at:  10.minutes.ago
  )
end

{
  "read_file" => "Read a file from the workspace.",
  "list_dir"  => "List the contents of a directory."
}.each do |name, description|
  filesystem_mcp.tools.find_or_create_by!(name: name) do |t|
    t.description  = description
    t.input_schema = { "type" => "object", "properties" => { "path" => { "type" => "string" } } }
    t.discovered_at = 10.minutes.ago
  end
end

admin.mcp_servers.find_or_create_by!(slug: "broken-demo") do |s|
  s.assign_attributes(
    name:           "Broken demo",
    transport_type: :http,
    url:            "https://broken.invalid/mcp",
    auth_type:      :none,
    tool_mode:      :all,
    status:         :error,
    last_error:     "Net::HTTPServerException: 503 Service Unavailable",
    last_checked_at: 2.minutes.ago
  )
end

# --- 9. Chat sessions + messages ---------------------------------------------
SEED_MODEL    = "sonnet"
SEED_PROVIDER = "claude-cli"

# Helper: rebuilds a deterministic transcript when a session has no messages.
def populate_messages(session, transcript)
  return unless session.messages.empty?
  base = session.last_active_at || Time.current
  transcript.each_with_index do |entry, idx|
    msg = session.messages.create!(
      role:           entry[:role],
      status:         entry.fetch(:status, :completed),
      model:          SEED_MODEL,
      provider:       SEED_PROVIDER,
      content_blocks: entry[:content_blocks],
      prompt_tokens:     entry[:prompt_tokens],
      completion_tokens: entry[:completion_tokens],
      cost_usd:          entry[:cost_usd],
      error_message:     entry[:error_message],
      created_at:        base - (transcript.size - idx).minutes,
      updated_at:        base - (transcript.size - idx).minutes
    )
    Array(entry[:tool_calls]).each do |tc|
      msg.tool_calls.create!(
        name:             tc[:name],
        provider_tool_id: tc[:provider_tool_id],
        source:           tc[:source],
        status:           tc[:status],
        input:            tc[:input],
        output:           tc[:output],
        started_at:       msg.created_at,
        finished_at:      msg.created_at + 1.second
      )
    end
  end
end

active_session = admin.chat_sessions.find_or_create_by!(title: "Designing the rate-limit retry loop") do |s|
  s.assign_attributes(model: SEED_MODEL, provider: SEED_PROVIDER, last_active_at: 2.hours.ago)
end
populate_messages(active_session, [
  { role: :user,      content_blocks: [ { "type" => "text", "text" => "What's the cleanest way to retry a rate-limited LLM call?" } ] },
  { role: :assistant, content_blocks: [ { "type" => "text", "text" => "Re-enqueue with the provider's `retry_after` as a job wait — keep the persisted Message in :rate_limited so the UI shows the pause." } ],
    prompt_tokens: 412, completion_tokens: 64, cost_usd: 0.002400 },
  { role: :user,      content_blocks: [ { "type" => "text", "text" => "Show me where Message::Streamable does that today." } ] },
  { role: :assistant, content_blocks: [ { "type" => "text", "text" => "I'll search the codebase." } ],
    prompt_tokens: 480, completion_tokens: 18, cost_usd: 0.002600,
    tool_calls: [ {
      name: "list_dir", provider_tool_id: "toolu_seed_listdir_01", source: :internal, status: :succeeded,
      input:  { "path" => "app/models/message" },
      output: { "entries" => %w[costable.rb forkable.rb streamable.rb] }
    } ] },
  { role: :tool,      content_blocks: [ { "type" => "text", "text" => "[list_dir] costable.rb, forkable.rb, streamable.rb" } ] },
  { role: :assistant, content_blocks: [ { "type" => "text", "text" => "It's the Llm::RateLimited rescue arm in `advance!` — it enqueues `Message::AdvanceJob` with `wait: retry_after`." } ],
    prompt_tokens: 612, completion_tokens: 84, cost_usd: 0.003900 }
])

pinned_session = admin.chat_sessions.find_or_create_by!(title: "Onboarding notes (pin me)") do |s|
  s.assign_attributes(model: SEED_MODEL, provider: SEED_PROVIDER, last_active_at: 1.day.ago)
end
populate_messages(pinned_session, [
  { role: :user,      content_blocks: [ { "type" => "text", "text" => "Where are the docs for the swarm orchestrator?" } ] },
  { role: :assistant, content_blocks: [ { "type" => "text", "text" => "Start at `docs/architecture/swarm.md` and `app/models/swarm_mission/decomposable.rb`." } ],
    prompt_tokens: 220, completion_tokens: 32, cost_usd: 0.001400 }
])
pinned_session.pin(user: admin)

archived_session = admin.chat_sessions.find_or_create_by!(title: "Old refactor sketch") do |s|
  s.assign_attributes(model: SEED_MODEL, provider: SEED_PROVIDER, last_active_at: 1.week.ago)
end
populate_messages(archived_session, [
  { role: :user,      content_blocks: [ { "type" => "text", "text" => "Try extracting Eventable into a Rails engine." } ] },
  { role: :assistant, content_blocks: [ { "type" => "text", "text" => "Not worth the indirection at this size — keep it as a concern." } ],
    prompt_tokens: 160, completion_tokens: 22, cost_usd: 0.001100 }
])
archived_session.archive(user: admin)

shared_session = admin.chat_sessions.find_or_create_by!(title: "Public: how MOP handles tenancy") do |s|
  s.assign_attributes(
    model:          SEED_MODEL,
    provider:       SEED_PROVIDER,
    last_active_at: 3.days.ago,
    share_token:    "seed-share-tenancy"
  )
end
populate_messages(shared_session, [
  { role: :user,      content_blocks: [ { "type" => "text", "text" => "How does multi-tenancy work in this app?" } ] },
  { role: :assistant, content_blocks: [ { "type" => "text", "text" => "Every user-owned model uses `belongs_to :user, default: -> { Current.user }`. Controllers set Current.user from the signed session cookie; that's the entire tenancy story." } ],
    prompt_tokens: 280, completion_tokens: 56, cost_usd: 0.001800 }
])

# Forked session — link via forked_from_id directly (the Forkable#fork helper
# copies messages live, which would double-write on re-seed).
forked_session = admin.chat_sessions.find_or_create_by!(title: "Designing the rate-limit retry loop (fork)") do |s|
  s.assign_attributes(
    model:          SEED_MODEL,
    provider:       SEED_PROVIDER,
    last_active_at: 1.hour.ago,
    forked_from:    active_session
  )
end
populate_messages(forked_session, [
  { role: :user,      content_blocks: [ { "type" => "text", "text" => "Continue from the fork point — what if retry_after is missing?" } ] },
  { role: :assistant, content_blocks: [ { "type" => "text", "text" => "Fall back to a 60s backoff and surface a warning event." } ],
    prompt_tokens: 210, completion_tokens: 18, cost_usd: 0.001000 }
])

# member1 sessions — one active, one archived, one with a rate-limited tail.
m1_active = member1.chat_sessions.find_or_create_by!(title: "Picking a CSS naming convention") do |s|
  s.assign_attributes(model: SEED_MODEL, provider: SEED_PROVIDER, last_active_at: 4.hours.ago)
end
populate_messages(m1_active, [
  { role: :user,      content_blocks: [ { "type" => "text", "text" => "Should I use BEM or utility classes?" } ] },
  { role: :assistant, content_blocks: [ { "type" => "text", "text" => "Neither here — this repo uses semantic CSS custom properties under @layer." } ],
    prompt_tokens: 180, completion_tokens: 28, cost_usd: 0.001200 }
])

m1_archived = member1.chat_sessions.find_or_create_by!(title: "Scratch: tmux argv escaping") do |s|
  s.assign_attributes(model: SEED_MODEL, provider: SEED_PROVIDER, last_active_at: 2.weeks.ago)
end
populate_messages(m1_archived, [
  { role: :user,      content_blocks: [ { "type" => "text", "text" => "Old notes." } ] }
])
m1_archived.archive(user: member1)

m1_ratelimited = member1.chat_sessions.find_or_create_by!(title: "Hit the rate limit, paused") do |s|
  s.assign_attributes(model: SEED_MODEL, provider: SEED_PROVIDER, last_active_at: 30.minutes.ago)
end
populate_messages(m1_ratelimited, [
  { role: :user,      content_blocks: [ { "type" => "text", "text" => "Generate 50 unit tests for this controller." } ] },
  { role: :assistant, content_blocks: [ { "type" => "text", "text" => "Working…" } ],
    status: :rate_limited, error_message: "Anthropic rate-limited; retry scheduled for 30s",
    prompt_tokens: 90, completion_tokens: 4, cost_usd: 0.000400 }
])

# member2 sessions — lean.
m2_first = member2.chat_sessions.find_or_create_by!(title: "First chat") do |s|
  s.assign_attributes(model: SEED_MODEL, provider: SEED_PROVIDER, last_active_at: 6.hours.ago)
end
populate_messages(m2_first, [
  { role: :user,      content_blocks: [ { "type" => "text", "text" => "Hello — am I configured correctly?" } ] },
  { role: :assistant, content_blocks: [ { "type" => "text", "text" => "Looks good. You have no skills installed yet — head to the Skills tab to enable some." } ],
    prompt_tokens: 80, completion_tokens: 24, cost_usd: 0.000500 }
])

member2.chat_sessions.find_or_create_by!(title: "Empty draft") do |s|
  s.assign_attributes(model: SEED_MODEL, provider: SEED_PROVIDER, last_active_at: 2.hours.ago)
end

# One chat in the admin's second project. Find-by `(user, title)` first so
# re-running the seed doesn't accidentally land it in the default project
# on the lookup (then route it to the side project on initialize).
side_chat = admin.chat_sessions.where(project: side_project)
                  .find_or_initialize_by(title: "Sample side-repo: README pass")
if side_chat.new_record?
  side_chat.assign_attributes(model: SEED_MODEL, provider: SEED_PROVIDER, last_active_at: 30.minutes.ago)
  side_chat.save!
end
populate_messages(side_chat, [
  { role: :user,      content_blocks: [ { "type" => "text", "text" => "Take a first pass at the README for this repo." } ] },
  { role: :assistant, content_blocks: [ { "type" => "text", "text" => "Reading README.md — it's still the seed stub. Want me to draft an actual intro section?" } ],
    prompt_tokens: 120, completion_tokens: 28, cost_usd: 0.000700 }
])

# --- 10. Scheduled jobs + runs -----------------------------------------------
paused_job = admin.scheduled_jobs.find_or_create_by!(name: "Daily standup digest") do |j|
  j.assign_attributes(
    cron:        "0 9 * * *",
    prompt:      "Summarize yesterday's commits across the team and surface anything blocked.",
    model:       SEED_MODEL,
    provider:    SEED_PROVIDER,
    skill_slugs: %w[summarize],
    next_run_at: Time.current.tomorrow.change(hour: 9)
  )
end
paused_job.pause(reason: "On break this week", user: admin)

hourly_job = admin.scheduled_jobs.find_or_create_by!(name: "Hourly security audit") do |j|
  j.assign_attributes(
    cron:        "0 * * * *",
    prompt:      "Scan the workspace for unexpected file modifications and report anomalies.",
    model:       SEED_MODEL,
    provider:    SEED_PROVIDER,
    skill_slugs: %w[code_review filesystem],
    last_run_at: 1.hour.ago,
    next_run_at: 1.hour.from_now
  )
end

if hourly_job.runs.empty?
  hourly_job.runs.create!(
    started_at: 5.hours.ago, finished_at: 5.hours.ago + 6.seconds, status: :succeeded,
    output: "No anomalies.", prompt_tokens: 320, completion_tokens: 64, cost_usd: 0.002100
  )
  hourly_job.runs.create!(
    started_at: 4.hours.ago, finished_at: 4.hours.ago + 5.seconds, status: :succeeded,
    output: "No anomalies.", prompt_tokens: 318, completion_tokens: 60, cost_usd: 0.002000
  )
  hourly_job.runs.create!(
    started_at: 3.hours.ago, finished_at: 3.hours.ago + 8.seconds, status: :failed,
    output: nil, error_message: "Llm::RateLimited: 429 from anthropic",
    exit_code: 1, prompt_tokens: 41, completion_tokens: 0, cost_usd: 0.000100
  )
  hourly_job.runs.create!(
    started_at: 2.hours.ago, finished_at: 2.hours.ago + 12.seconds, status: :cancelled,
    output: nil, error_message: "Cancelled by user mid-run",
    prompt_tokens: 120, completion_tokens: 0, cost_usd: 0.000700
  )
  hourly_job.runs.create!(
    started_at: 1.hour.ago, finished_at: 1.hour.ago + 7.seconds, status: :succeeded,
    output: "No anomalies.", prompt_tokens: 322, completion_tokens: 70, cost_usd: 0.002200
  )
end

admin.scheduled_jobs.find_or_create_by!(name: "Weekly metrics roll-up") do |j|
  j.assign_attributes(
    cron:        "0 0 * * 0",
    prompt:      "Compute weekly token usage and post a digest to the dashboard.",
    model:       SEED_MODEL,
    provider:    SEED_PROVIDER,
    skill_slugs: [],
    last_run_at: nil
    # next_run_at left to the before_validation default
  )
end

member1.scheduled_jobs.find_or_create_by!(name: "Refresh stale TODOs") do |j|
  j.assign_attributes(
    cron:        "30 14 * * 1",
    prompt:      "Walk the codebase for TODO comments older than 6 months and list them.",
    model:       SEED_MODEL,
    provider:    SEED_PROVIDER,
    skill_slugs: %w[filesystem]
  )
end

# --- 11. Swarm missions + assignments + events + checkpoints ----------------
backend_profile  = AgentProfile.find_by(slug: "backend")
frontend_profile = AgentProfile.find_by(slug: "frontend")
reviewer_profile = AgentProfile.find_by(slug: "reviewer")

billing_mission = admin.swarm_missions.find_or_create_by!(title: "Refactor billing module") do |m|
  m.assign_attributes(
    created_by: admin,
    goal:       "Extract billing concerns out of User into a Billing namespace and update all callers.",
    state:      :complete,
    mode:       :auto
  )
end

if billing_mission.assignments.empty? && backend_profile && reviewer_profile
  a1 = billing_mission.assignments.create!(
    agent_profile: backend_profile,
    task:          "Carve out app/models/billing/* and move dunning + invoice logic from User.",
    state:         :completed,
    rationale:     "Backend profile owns Rails models and ActiveRecord moves.",
    dispatched_at: 2.days.ago,
    finished_at:   2.days.ago + 35.minutes
  )
  a2 = billing_mission.assignments.create!(
    agent_profile: frontend_profile || backend_profile,
    task:          "Update settings/billing.html.erb to read from the new Billing::Account model.",
    state:         :completed,
    depends_on:    [ a1.id ],
    dispatched_at: 2.days.ago + 36.minutes,
    finished_at:   2.days.ago + 50.minutes
  )
  a3 = billing_mission.assignments.create!(
    agent_profile: reviewer_profile,
    task:          "Read the diff, check for missed callers and tests.",
    state:         :completed,
    depends_on:    [ a1.id, a2.id ],
    review_required: true,
    dispatched_at: 2.days.ago + 51.minutes,
    finished_at:   2.days.ago + 1.hour + 5.minutes
  )

  SwarmEvent.log!(mission: billing_mission, kind: "decomposed", message: "Plan parsed into 3 assignments", data: { count: 3 }, occurred_at: 2.days.ago)
  SwarmEvent.log!(mission: billing_mission, assignment: a1, kind: "dispatched", message: "a1 dispatched",     occurred_at: 2.days.ago + 1.minute)
  SwarmEvent.log!(mission: billing_mission, assignment: a1, kind: "completed",  message: "a1 done",            occurred_at: 2.days.ago + 35.minutes)
  SwarmEvent.log!(mission: billing_mission, assignment: a2, kind: "dispatched", message: "a2 dispatched",     occurred_at: 2.days.ago + 36.minutes)
  SwarmEvent.log!(mission: billing_mission, assignment: a2, kind: "completed",  message: "a2 done",            occurred_at: 2.days.ago + 50.minutes)
  SwarmEvent.log!(mission: billing_mission, assignment: a3, kind: "completed",  message: "Review approved",   occurred_at: 2.days.ago + 1.hour + 5.minutes)

  a1.checkpoints.create!(
    state_label:   "completed",
    runtime_state: { "files_touched" => 7 },
    files_changed: %w[app/models/billing/account.rb app/models/billing/invoice.rb test/models/billing/account_test.rb],
    commands_run:  [ "bin/rails test test/models/billing", "bin/rubocop -A" ],
    result:        "Billing concerns extracted; tests green.",
    next_action:   "Hand off to frontend assignment.",
    raw:           "===HERMES CHECKPOINT===\nstate_label: completed\nresult: Billing concerns extracted; tests green.\n===END CHECKPOINT==="
  )
  a3.checkpoints.create!(
    state_label:   "completed",
    runtime_state: { "review_outcome" => "approved" },
    files_changed: [],
    commands_run:  [],
    result:        "Reviewed, approved.",
    next_action:   "None; mission complete.",
    raw:           "===HERMES CHECKPOINT===\nstate_label: completed\nresult: Reviewed, approved.\n===END CHECKPOINT==="
  )
end

latency_mission = admin.swarm_missions.find_or_create_by!(title: "Investigate latency regression") do |m|
  m.assign_attributes(
    created_by: admin,
    goal:       "Find why p95 dashboard load time jumped 3x after the Solid Cable rollout.",
    state:      :executing,
    mode:       :auto
  )
end

if latency_mission.assignments.empty? && backend_profile && reviewer_profile
  running = latency_mission.assignments.create!(
    agent_profile: backend_profile,
    task:          "Capture flamegraphs of the dashboard render path with stackprof.",
    state:         :running,
    dispatched_at: 20.minutes.ago
  )
  latency_mission.assignments.create!(
    agent_profile: reviewer_profile,
    task:          "Once flamegraphs land, identify the top 3 hot spots and propose fixes.",
    state:         :pending,
    depends_on:    [ running.id ]
  )
  SwarmEvent.log!(mission: latency_mission, kind: "decomposed", message: "Plan parsed into 2 assignments", data: { count: 2 }, occurred_at: 21.minutes.ago)
  SwarmEvent.log!(mission: latency_mission, assignment: running, kind: "dispatched", message: "Backend dispatched", occurred_at: 20.minutes.ago)
end

admin.swarm_missions.find_or_create_by!(title: "Migrate to Solid Cable") do |m|
  m.assign_attributes(
    created_by:          admin,
    goal:                "Replace Redis-backed ActionCable with Solid Cable, keep Turbo Streams working.",
    state:               :planning_failed,
    mode:                :auto,
    decomposition_notes: "LLM emitted invalid JSON in the second decomposition attempt; aborting. " \
                         "Manual retry recommended."
  )
end

cancelled_mission = admin.swarm_missions.find_or_create_by!(title: "Cancelled scratchpad") do |m|
  m.assign_attributes(
    created_by: admin,
    goal:       "Explore moving the supervisor to a gRPC transport.",
    state:      :cancelled,
    mode:       :manual
  )
end

unless cancelled_mission.reload.respond_to?(:cancellation) && cancelled_mission.try(:cancellation)
  SwarmMission::Cancellation.find_or_create_by!(swarm_mission: cancelled_mission) do |c|
    c.user   = admin
    c.reason = "Rolled into a future epic — not pursuing standalone."
  end
end

# A swarm mission anchored to the side project — demonstrates that
# mission.project.working_directory routes per project.
side_mission = admin.swarm_missions.where(project: side_project)
                     .find_or_initialize_by(title: "Sample side-repo: bootstrap")
if side_mission.new_record? && backend_profile
  side_mission.assign_attributes(
    created_by: admin,
    goal:       "Land the initial README + a minimal Rakefile so the side repo is a real project.",
    state:      :planning,
    mode:       :manual
  )
  side_mission.save!
end

# --- 12. Terminal sessions (admin only) --------------------------------------
admin.terminal_sessions.find_or_create_by!(tmux_session_name: "mop-seed-live") do |t|
  t.assign_attributes(cwd: ".", cols: 120, rows: 40, status: :live, last_activity_at: 1.minute.ago)
end

admin.terminal_sessions.find_or_create_by!(tmux_session_name: "mop-seed-detached") do |t|
  t.assign_attributes(cwd: ".", cols: 120, rows: 40, status: :detached, last_activity_at: 15.minutes.ago)
end

admin.terminal_sessions.find_or_create_by!(tmux_session_name: "mop-seed-terminated") do |t|
  t.assign_attributes(cwd: ".", cols: 120, rows: 40, status: :terminated, last_activity_at: 3.hours.ago)
end

# One terminal in the side project so the Terminals page also reflects the
# switcher state when the operator flips projects.
admin.terminal_sessions.where(project: side_project)
     .find_or_create_by!(tmux_session_name: "mop-seed-side") do |t|
       t.assign_attributes(cwd: ".", cols: 120, rows: 40, status: :detached, last_activity_at: 20.minutes.ago)
     end

# --- 13. Summary -------------------------------------------------------------
puts "[seed] done"
puts "[seed]   admin:   admin@test.com  / #{SEED_PASSWORD}"
puts "[seed]   member1: member1@test.com / #{SEED_PASSWORD}"
puts "[seed]   member2: member2@test.com / #{SEED_PASSWORD}  (no skills installed)"
puts "[seed]   projects:"
admin.projects.order(default: :desc, created_at: :asc).each do |p|
  marker = p.default? ? "default" : "side"
  puts "[seed]     - #{p.name.ljust(20)} #{marker.ljust(8)} #{p.working_directory}"
end
