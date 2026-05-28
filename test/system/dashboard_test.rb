require "application_system_test_case"

class DashboardTest < ApplicationSystemTestCase
  test "dashboard updates when a JobRun finishes" do
    sign_in(users(:one))
    visit root_path
    # The "Agent Roster" and "Activity" section headings prove the dashboard
    # rendered before we start poking at JobRun state. (The eyebrow text has
    # changed across header redesigns; these section headings are stable.)
    assert_text "Agent Roster"
    assert_text "Activity"
    job_runs(:succeeded_one).update!(status: :failed)
    # Status renders inside a .badge span, which CSS upper-cases via
    # text-transform (see components.css). Capybara's assert_text matches
    # the visible text after CSS, not the raw HTML, so assert the rendered
    # form.
    using_wait_time(3) { assert_text "FAILED" }
  end
end
