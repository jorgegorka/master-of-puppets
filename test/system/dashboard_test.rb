require "application_system_test_case"

class DashboardTest < ApplicationSystemTestCase
  test "dashboard updates when a JobRun finishes" do
    sign_in(users(:one))
    visit root_path
    assert_text "Dashboard"
    job_runs(:succeeded_one).update!(status: :failed)
    # Status renders inside a .badge span, which CSS upper-cases via
    # text-transform (see components.css). Capybara's assert_text matches
    # the visible text after CSS, not the raw HTML, so assert the rendered
    # form.
    using_wait_time(3) { assert_text "FAILED" }
  end
end
