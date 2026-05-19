require "test_helper"

class CommandPaletteControllerTest < ActionDispatch::IntegrationTest
  setup { sign_in_as users(:one) }

  test "show returns recent chats with no query" do
    Current.user.chat_sessions.create!(title: "Recent chat", model: "claude-opus-4-7", provider: "anthropic")
    get command_palette_path
    assert_response :success
    json = JSON.parse(response.body)
    assert json.key?("chats")
    assert_kind_of Array, json["chats"]
    assert(json["chats"].any? { |c| c["title"] == "Recent chat" })
  end

  test "show with query filters chat titles" do
    Current.user.chat_sessions.create!(title: "Unicorn parade", model: "claude-opus-4-7", provider: "anthropic")
    Current.user.chat_sessions.create!(title: "Mundane planning", model: "claude-opus-4-7", provider: "anthropic")
    get command_palette_path(q: "Unicorn")
    json = JSON.parse(response.body)
    titles = json["chats"].map { _1["title"] }
    assert_includes titles, "Unicorn parade"
    refute_includes titles, "Mundane planning"
  end

  test "show with query filters scheduled jobs by name" do
    Current.user.scheduled_jobs.create!(
      name:     "Nightly digest",
      cron:     "0 3 * * *",
      prompt:   "Summarise",
      model:    "claude-opus-4-7",
      provider: "anthropic"
    )
    get command_palette_path(q: "Nightly")
    json = JSON.parse(response.body)
    titles = json["jobs"].map { _1["title"] }
    assert_includes titles, "Nightly digest"
  end

  test "show with query filters swarm missions by title or goal" do
    SwarmMission.create!(title: "Polish landing page", goal: "make it nice")
    SwarmMission.create!(title: "Other thing",         goal: "polish copy")
    get command_palette_path(q: "polish")
    json = JSON.parse(response.body)
    titles = json["missions"].map { _1["title"] }
    assert_includes titles, "Polish landing page"
    assert_includes titles, "Other thing"
  end

  test "show is scoped to Current.user (no cross-tenant leakage)" do
    foreign = users(:member)
    foreign.chat_sessions.create!(title: "FOREIGN_TOKEN", model: "claude-opus-4-7", provider: "anthropic")
    get command_palette_path(q: "FOREIGN_TOKEN")
    json = JSON.parse(response.body)
    assert_empty json["chats"]
  end

  test "show is scoped to Current.user for scheduled jobs" do
    foreign = users(:member)
    foreign.scheduled_jobs.create!(
      name:     "FOREIGN_JOB",
      cron:     "0 3 * * *",
      prompt:   "x",
      model:    "claude-opus-4-7",
      provider: "anthropic"
    )
    get command_palette_path(q: "FOREIGN_JOB")
    json = JSON.parse(response.body)
    assert_empty json["jobs"]
  end

  test "requires sign-in" do
    delete session_path
    get command_palette_path
    assert_redirected_to new_session_path
  end

  test "sanitises LIKE wildcards in the query" do
    Current.user.chat_sessions.create!(title: "Normal", model: "claude-opus-4-7", provider: "anthropic")
    # "%" is a LIKE wildcard. Without sanitize_sql_like it would match
    # every row; with sanitisation it should match literal "%" characters
    # only — of which there are none in the fixture above.
    get command_palette_path(q: "%")
    json = JSON.parse(response.body)
    titles = json["chats"].map { _1["title"] }
    refute_includes titles, "Normal"
  end

  test "empty query returns recent buckets for chats, jobs, missions" do
    get command_palette_path
    json = JSON.parse(response.body)
    %w[chats memory skills jobs missions].each do |kind|
      assert json.key?(kind), "expected json to include #{kind}"
      assert_kind_of Array, json[kind]
    end
  end
end
