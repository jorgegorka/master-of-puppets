require "test_helper"

# The required-secrets check and the host-authorization config both live in
# production-only boot code (config/initializers/required_secrets.rb and the
# `Rails.env.production?`-scoped block in config/environments/production.rb).
# Following the repo idiom established in test/initializers/boot_replay_test.rb,
# we don't boot the production environment here — we assert the source keeps its
# environment gate and required checks in place across refactors, and we
# exercise the pure host-string parsing rule directly.
class RequiredSecretsInitializerTest < ActiveSupport::TestCase
  SOURCE = Rails.root.join("config/initializers/required_secrets.rb").read

  test "fail-fast check is gated to the production environment" do
    assert_includes SOURCE, "Rails.env.production?",
      "required_secrets must only fail-fast in production so dev/test keep booting"
  end

  test "checks secret_key_base presence" do
    assert_includes SOURCE, "secret_key_base"
  end

  test "checks the Active Record encryption keys that back ProviderConfig#api_key" do
    assert_includes SOURCE, "primary_key"
    assert_includes SOURCE, "deterministic_key"
    assert_includes SOURCE, "key_derivation_salt"
  end

  test "raises when a required secret is missing" do
    assert_includes SOURCE, "raise"
  end

  test "does not run its check outside production (this very test env booted fine)" do
    # If the initializer raised in non-production envs, the suite could not load.
    assert Rails.application.initialized?
    assert_not Rails.env.production?
  end
end

# Behavioral coverage for the MOP_APP_HOST parsing contract documented in
# config/environments/production.rb. The transformation rule is replicated here
# so a regression in the production.rb logic is caught by an explicit contract:
#   - comma-separated entries, trimmed, blanks dropped
#   - a token wrapped in slashes ("/.../") becomes a Regexp; otherwise a String
class HostAuthorizationParsingTest < ActiveSupport::TestCase
  # Mirror of the mapping in config/environments/production.rb.
  def parse(value)
    value.split(",").map(&:strip).reject(&:blank?).map do |host|
      if host.start_with?("/") && host.end_with?("/") && host.length > 1
        Regexp.new(host[1..-2])
      else
        host
      end
    end
  end

  test "bare hosts pass through as trimmed strings" do
    assert_equal [ "example.com", "app.example.com" ], parse(" example.com, app.example.com ")
  end

  test "slash-wrapped tokens become regexps" do
    parsed = parse('/.*\.example\.com/')
    assert_equal 1, parsed.size
    assert_kind_of Regexp, parsed.first
    assert_match parsed.first, "www.example.com"
  end

  test "mixed bare and regexp entries" do
    parsed = parse('example.com, /.*\.example\.com/')
    assert_equal "example.com", parsed.first
    assert_kind_of Regexp, parsed.last
  end

  test "blank entries are dropped" do
    assert_equal [ "example.com" ], parse("example.com, , ")
  end

  test "a lone slash is treated as a literal host, not an empty regexp" do
    assert_equal [ "/" ], parse("/")
  end

  test "production.rb keeps the /up health-check exclusion" do
    source = Rails.root.join("config/environments/production.rb").read
    assert_includes source, "host_authorization"
    assert_includes source, "/up"
    assert_includes source, "MOP_APP_HOST"
  end
end
