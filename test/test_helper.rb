ENV["RAILS_ENV"] ||= "test"
require_relative "../config/environment"
require "rails/test_help"

require "webmock/minitest"
require_relative "support/method_stub"
require_relative "support/llm_stubs"
require_relative "support/api_bearer_helpers"
require_relative "support/sse_assertions"

# Allow Capybara/Selenium loopback traffic through WebMock.
# Selenium talks to chromedriver on 127.0.0.1 / ::1 which `allow_localhost: true`
# doesn't always cover, so we whitelist the loopback IPs explicitly.
WebMock.disable_net_connect!(
  allow_localhost: true,
  allow: %w[127.0.0.1 ::1]
)

module ActiveSupport
  class TestCase
    # Run tests in parallel with specified workers
    parallelize(workers: :number_of_processors)

    # Map fixture file names to their namespaced model classes so the fixture
    # loader can resolve `belongs_to` references like `swarm_mission: alpha`.
    set_fixture_class swarm_mission_cancellations: "SwarmMission::Cancellation"

    # Setup all fixtures in test/fixtures/*.yml for all tests in alphabetical order.
    fixtures :all

    setup do
      Current.session    = sessions(:one) if Session.exists?(sessions(:one).id)
      Current.user       = Current.session&.user
      Current.project    = Current.user&.default_project
      Current.ip_address = "127.0.0.1"
      Current.user_agent = "test-agent"
    rescue ActiveRecord::Fixture::FixtureError, NoMethodError
      # No sessions fixture available in this test class
    end

    teardown do
      Current.reset
    end
  end
end

# Integration tests authenticate over the HTTP boundary by POSTing to the
# sessions controller. Rack::Test's cookie jar can't sign cookies directly, so
# we drive the real sign-in flow — same path the user takes — and inherit the
# signed session cookie from the response.
module ControllerSignInHelpers
  # Every fixture user shares the password "supersecret123" (its bcrypt digest is
  # baked into test/fixtures/users.yml). We POST that known password through the
  # real sign-in flow instead of mutating the user — keeping updated_at / audit /
  # password-change assertions trustworthy for the test under inspection.
  def sign_in_as(user, password: "supersecret123")
    post session_path, params: { email: user.email, password: password }
  end
end

class ActionDispatch::IntegrationTest
  include ControllerSignInHelpers

  # Rack::Attack persists throttle counters in its own cache store
  # (MemoryStore in test — see config/initializers/rack_attack.rb).
  # The store is process-global, so without an explicit reset prior
  # integration tests would bleed counters into the next ones (e.g. a
  # sign-in test could 429 on its first POST because an earlier test
  # already pushed the IP over the limit).
  setup do
    Rack::Attack.cache.store.clear if defined?(Rack::Attack) && Rack::Attack.enabled
  end
end
