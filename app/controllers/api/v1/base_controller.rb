module Api
  module V1
    # Foundation controller for the OpenAI-compatible /v1/* API. Stateless —
    # inherits from ActionController::API so there's no session, no flash, no
    # CSRF. Authentication is bearer-token-only: clients pass
    # `Authorization: Bearer <prefix>.<secret>` and we look the token up via
    # ApiToken.authenticate. On failure we return OpenAI-shaped JSON errors.
    class BaseController < ActionController::API
      before_action :authenticate_with_api_token!

      private
        def authenticate_with_api_token!
          presented = bearer_token_from_header
          if presented.blank?
            render_openai_error(
              message: "Missing API key in Authorization header.",
              type:    "invalid_request_error",
              code:    "invalid_api_key",
              status:  :unauthorized
            )
            return
          end

          token = ApiToken.authenticate(presented)
          if token.blank?
            render_openai_error(
              message: "Invalid API key.",
              type:    "invalid_request_error",
              code:    "invalid_api_key",
              status:  :unauthorized
            )
            return
          end

          Current.user       = token.user
          Current.api_token  = token
          Current.ip_address = request.remote_ip
          Current.user_agent = request.user_agent
          token.authenticate_used!
        end

        # Extracts the "<prefix>.<secret>" payload from the Authorization
        # header. Returns nil for missing or malformed (non-Bearer) values so
        # the caller can render a 401. Matches Rails' own TOKEN_REGEX:
        # case-insensitive scheme + any whitespace separator, so
        # "bearer abc.def" and "Bearer\tabc.def" both parse.
        def bearer_token_from_header
          header = request.authorization.to_s
          return nil unless header =~ /\ABearer\s+(.+)\z/i

          Regexp.last_match(1).strip.presence
        end

        # Renders an OpenAI-compatible error envelope. Reused by every /v1/*
        # controller so the wire shape stays consistent across endpoints.
        def render_openai_error(message:, type:, code:, status:)
          render status: status, json: {
            error: {
              message: message,
              type:    type,
              code:    code
            }
          }
        end
    end
  end
end
