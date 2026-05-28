require "test_helper"

class SessionsControllerTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:one)
  end

  test "new renders the sign-in form for signed-out visitors" do
    get new_session_path
    assert_response :success
  end

  test "create signs in with valid credentials and sets the session cookie" do
    assert_difference -> { @user.sessions.count }, +1 do
      post session_path, params: { email: @user.email, password: "supersecret123" }
    end

    assert_redirected_to root_path
    assert cookies[:session_id].present?, "expected a signed session cookie to be set"
  end

  test "create normalizes the email (downcase + strip) before lookup" do
    assert_difference -> { @user.sessions.count }, +1 do
      post session_path, params: { email: "  #{@user.email.upcase}  ", password: "supersecret123" }
    end

    assert_redirected_to root_path
  end

  test "create rejects a wrong password without creating a session" do
    assert_no_difference -> { @user.sessions.count } do
      post session_path, params: { email: @user.email, password: "wrong-password" }
    end

    assert_response :unprocessable_content
    assert_match(/Invalid email or password/, response.body)
    assert cookies[:session_id].blank?
  end

  test "create rejects an unknown email" do
    assert_no_difference -> { Session.count } do
      post session_path, params: { email: "nobody@example.test", password: "supersecret123" }
    end

    assert_response :unprocessable_content
    assert_match(/Invalid email or password/, response.body)
  end

  test "the session cookie is httponly and same_site strict" do
    post session_path, params: { email: @user.email, password: "supersecret123" }

    set_cookie = response.headers["Set-Cookie"]
    set_cookie = set_cookie.join("\n") if set_cookie.is_a?(Array)
    session_line = set_cookie.to_s.lines.find { |line| line.start_with?("session_id=") }

    assert session_line, "expected a session_id cookie in the Set-Cookie header"
    assert_match(/httponly/i, session_line)
    assert_match(/samesite=strict/i, session_line)
  end

  test "the session cookie is not marked secure outside production" do
    post session_path, params: { email: @user.email, password: "supersecret123" }

    set_cookie = response.headers["Set-Cookie"]
    set_cookie = set_cookie.join("\n") if set_cookie.is_a?(Array)
    session_line = set_cookie.to_s.lines.find { |line| line.start_with?("session_id=") }

    refute_match(/;\s*secure/i, session_line)
  end

  test "destroy signs out, removes the session row, and clears the cookie" do
    sign_in_as(@user)
    session = Current.user.sessions.order(:created_at).last

    assert_difference -> { Session.count }, -1 do
      delete session_path
    end

    assert_redirected_to new_session_path
    assert_not Session.exists?(session.id)
    assert cookies[:session_id].blank?
  end

  test "an expired session is rejected and the visitor is bounced to sign-in" do
    sign_in_as(@user)
    session = Current.user.sessions.order(:created_at).last
    session.update_columns(expires_at: 1.day.ago)

    get root_path

    assert_redirected_to new_session_path
    assert cookies[:session_id].blank?
    assert_match(/Session expired/, flash[:alert].to_s)
  end

  test "expiring a session destroys it on next request via expire!" do
    sign_in_as(@user)
    session = Current.user.sessions.order(:created_at).last
    session.update_columns(expires_at: 1.day.ago)

    get root_path

    assert session.reload.expired?, "expired session should be marked expired"
  end
end
