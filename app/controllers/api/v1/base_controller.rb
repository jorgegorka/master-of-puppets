module Api
  module V1
    # Foundation controller for the OpenAI-compatible /v1/* API. Stateless —
    # inherits from ActionController::API so there's no session, no flash, no
    # CSRF. Authentication is bearer-token-only: clients pass
    # `Authorization: Bearer <prefix>.<secret>` and we look the token up via
    # ApiToken.authenticate. On failure we return OpenAI-shaped JSON errors.
    class BaseController < ActionController::API
      # Shared with config/initializers/rack_attack.rb so the API throttle's
      # token-prefix key extraction and this controller's auth check stay in
      # lockstep — if one ever loosens or tightens what it accepts, the other
      # follows automatically. Case-insensitive scheme + any whitespace
      # separator, matching Rails' own TOKEN_REGEX shape.
      BEARER_REGEX = /\ABearer\s+(.+)\z/i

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
          Current.project    = token.user.default_project
          Current.ip_address = request.remote_ip
          Current.user_agent = request.user_agent
          token.authenticate_used!
        end

        # Renders a 403 OpenAI-shape error and halts the action unless the
        # authenticated token carries `scope`. Endpoints declare the scope they
        # need (e.g. `before_action -> { require_scope!("chat") }`); a token
        # with no declared scopes is unrestricted and always passes.
        def require_scope!(scope)
          return if Current.api_token&.permits?(scope)

          render_openai_error(
            message: "This API key does not have the required scope: #{scope}.",
            type:    "invalid_request_error",
            code:    "insufficient_scope",
            status:  :forbidden
          )
        end

        # Extracts the "<prefix>.<secret>" payload from the Authorization
        # header. Returns nil for missing or malformed (non-Bearer) values so
        # the caller can render a 401. Uses BEARER_REGEX (shared with
        # Rack::Attack) so "bearer abc.def" and "Bearer\tabc.def" both parse.
        def bearer_token_from_header
          header = request.authorization.to_s
          return nil unless (m = header.match(BEARER_REGEX))

          m[1].strip.presence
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

        # 429 envelope for an upstream Llm::RateLimited. Mirrors OpenAI's own
        # rate-limit error shape and sets Retry-After so well-behaved clients
        # back off for the provider-advised interval.
        def render_rate_limited(retry_after)
          response.headers["Retry-After"] = retry_after.to_i.to_s if retry_after
          render_openai_error(
            message: "Rate limit reached. Please retry after #{retry_after.to_i} seconds.",
            type:    "rate_limit_error",
            code:    "rate_limit_exceeded",
            status:  :too_many_requests
          )
        end

        # 500 envelope for anything that escaped the per-endpoint rescues
        # (tool-loop blowups, unexpected adapter failures). Keeps the wire
        # shape OpenAI-compatible instead of leaking an HTML 500 page.
        def render_server_error(message = "The server had an error processing your request.")
          render_openai_error(
            message: message,
            type:    "server_error",
            code:    "server_error",
            status:  :internal_server_error
          )
        end
    end
  end
end
