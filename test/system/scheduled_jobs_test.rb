require "application_system_test_case"

class ScheduledJobsTest < ApplicationSystemTestCase
  include ActiveJob::TestHelper

  test "user creates a job, runs it manually, sees the run on the dashboard" do
    # Stub the LLM adapter so the run completes deterministically.
    # restore_llm_adapter is called automatically by ApplicationSystemTestCase
    # teardown.
    stub_llm_adapter_with_completion("Run output text.")

    sign_in(users(:one))
    visit scheduled_jobs_path
    click_on "New job"

    fill_in "Name",   with: "Daily summary"
    fill_in "Cron",   with: "0 9 * * *"
    fill_in "Prompt", with: "Hi"
    click_on "Create"

    # ScheduledJobsController#create redirects to the job's show page; the
    # application layout intentionally doesn't render flash globally
    # (individual settings views inline it). Assert against the show page's
    # own content instead so the test stays decoupled from flash plumbing.
    assert_text "Daily summary"
    assert_text "0 9 * * *"

    # Drain the queue around the "Run now" click so RunnerJob#perform runs
    # synchronously and the JobRun reaches :succeeded before we assert.
    # Status renders inside a .badge span which CSS upper-cases — assert
    # the visible "SUCCEEDED", not the raw "succeeded".
    perform_enqueued_jobs do
      click_on "Run now"
      using_wait_time(5) { assert_text "SUCCEEDED" }
    end

    visit root_path  # dashboard
    assert_text "Daily summary"
    assert_text "SUCCEEDED"
  end
end
