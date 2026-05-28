require "test_helper"

class ApiTokenTest < ActiveSupport::TestCase
  test "create_with_secret returns plaintext only once" do
    record, raw = ApiToken.create_with_secret!(user: users(:one), name: "cli")
    assert raw.include?(".")
    prefix, _ = raw.split(".", 2)
    assert_equal record.prefix, prefix
  end

  test "authenticate matches valid token" do
    _, raw = ApiToken.create_with_secret!(user: users(:one), name: "cli")
    assert ApiToken.authenticate(raw)
    refute ApiToken.authenticate(raw + "x")
    refute ApiToken.authenticate("bogus")
    refute ApiToken.authenticate(nil)
  end

  test "default user is Current.user" do
    Current.user = users(:one)
    token = ApiToken.create!(name: "cli", prefix: "abc12345", token: "x" * 32)
    assert_equal users(:one), token.user
  end

  test "authenticate_used! bumps last_used_at on first call" do
    token = ApiToken.create_with_secret!(user: users(:one), name: "x").first
    token.update_column(:last_used_at, nil)
    assert_difference -> { Event.where(action: "api_token_used").count }, 1 do
      token.authenticate_used!
    end
    assert_not_nil token.reload.last_used_at
  end

  test "authenticate_used! is throttled within the window" do
    token = ApiToken.create_with_secret!(user: users(:one), name: "x").first
    token.update_column(:last_used_at, 1.minute.ago)
    assert_no_difference -> { Event.where(action: "api_token_used").count } do
      token.authenticate_used!
    end
  end

  test "permits? is true for any scope when scopes are empty (unrestricted)" do
    token = ApiToken.create_with_secret!(user: users(:one), name: "x").first
    assert token.permits?("chat")
    assert token.permits?(:anything)
  end

  test "permits? gates on the declared scope list" do
    token, _ = ApiToken.create_with_secret!(user: users(:one), name: "x", scopes: [ "chat" ])
    assert token.permits?("chat")
    assert token.permits?(:chat)
    refute token.permits?("admin")
  end

  test "authenticate_used! re-bumps after throttle window" do
    token = ApiToken.create_with_secret!(user: users(:one), name: "x").first
    token.update_column(:last_used_at, (ApiToken::USED_EVENT_THROTTLE + 1.minute).ago)
    assert_difference -> { Event.where(action: "api_token_used").count }, 1 do
      token.authenticate_used!
    end
  end
end
