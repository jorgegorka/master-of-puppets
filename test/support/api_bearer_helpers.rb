# Helper for integration tests that drive /v1/* endpoints over the HTTP
# boundary. Issues a real ApiToken (so the prefix/secret are stored exactly
# as production would) and builds the matching Authorization header.
module ApiBearerHelpers
  # Issues a new ApiToken for the user, returning [record, raw_token]. The
  # raw token has the "<prefix>.<secret>" wire shape and is the value clients
  # send in `Authorization: Bearer ...`.
  def issue_api_token!(user:, name: "test")
    ApiToken.create_with_secret!(user: user, name: name)
  end

  # Build a headers hash with a bearer token. Pass `extra` for additional
  # headers (e.g. Content-Type) and they're merged on top.
  def bearer_headers(raw_token, extra = {})
    { "Authorization" => "Bearer #{raw_token}" }.merge(extra)
  end
end

class ActionDispatch::IntegrationTest
  include ApiBearerHelpers
end
