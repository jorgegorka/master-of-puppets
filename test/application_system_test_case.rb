require "test_helper"
require "capybara/rails"
require "capybara/minitest"

class ApplicationSystemTestCase < ActionDispatch::SystemTestCase
  driven_by :selenium, using: :headless_chrome, screen_size: [ 1400, 1400 ]

  # System tests share one process and one Capybara IP, so the per-IP
  # /session throttle (5/min, see config/initializers/rack_attack.rb)
  # would 429 the 6th sign-in. Mirror the reset that ActionDispatch::
  # IntegrationTest already does in test_helper.rb.
  setup do
    Rack::Attack.cache.store.clear if defined?(Rack::Attack) && Rack::Attack.enabled
  end

  teardown { restore_llm_adapter }

  def sign_in(user, password: "supersecret123")
    visit new_session_path
    fill_in "Email", with: user.email
    fill_in "Password", with: password
    click_button "Sign in"
    # The primary navbar only renders for an authenticated session, so it is a
    # layout-stable signal that sign-in succeeded (the dashboard heading text
    # has changed across header redesigns; the nav landmark has not).
    assert_selector "nav[aria-label='Primary']"
  end
end
