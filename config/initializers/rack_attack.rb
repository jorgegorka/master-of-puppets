# Throttles for `/session` (sign-in brute-force) and `/v1/*` (API flood).
# Backed by Rails.cache (Solid Cache) in production so we don't need Redis;
# in test we explicitly install a per-process MemoryStore because
# `config.cache_store = :null_store` in test env would otherwise never
# increment a counter and every throttle would be a no-op.
#
# Phase 7 § 7.9 + § 7.15. The responder is path-branched:
# HTML for /session (sign-in brute force), OpenAI-shape JSON for /v1/*
# (so SDK clients see a familiar error envelope), plain text otherwise.

# Gate: developers shouldn't hit themselves with 429s while click-testing,
# so we only arm Rack::Attack in production + test by default. Override
# with MOP_RACK_ATTACK_ENABLED=1 to exercise it in development.
rack_attack_enabled =
  case ENV["MOP_RACK_ATTACK_ENABLED"]
  when "1", "true" then true
  when "0", "false" then false
  else Rails.env.production? || Rails.env.test?
  end

Rack::Attack.enabled = rack_attack_enabled

if rack_attack_enabled
  # Test env uses `:null_store` for Rails.cache (see config/environments/test.rb),
  # which would silently swallow every increment. Give Rack::Attack its own
  # per-process MemoryStore so throttle counters actually tick during tests.
  Rack::Attack.cache.store =
    if Rails.env.test?
      ActiveSupport::Cache::MemoryStore.new
    else
      Rails.cache
    end

  # Limits exposed as constants so they're greppable and so an operator
  # can dial them down in an emergency via env. Defaults match the
  # Phase 7 plan: 5/min sign-in, 60/min API.
  Rack::Attack::SIGN_IN_LIMIT = Integer(ENV.fetch("MOP_RACK_ATTACK_SIGN_IN_LIMIT", 5))
  Rack::Attack::API_V1_LIMIT  = Integer(ENV.fetch("MOP_RACK_ATTACK_API_V1_LIMIT", 60))

  # Brute-force protection for sign-in: 5 POSTs to /session per IP per
  # minute. Returns 429 for the remainder of the window. Keyed on
  # `req.ip` (Rack handles X-Forwarded-For via ActionDispatch::RemoteIp
  # upstream).
  Rack::Attack.throttle("login/ip", limit: Rack::Attack::SIGN_IN_LIMIT, period: 1.minute) do |req|
    req.ip if req.path == "/session" && req.post?
  end

  # API flood protection: 60 /v1/* requests per ApiToken prefix per
  # minute. Falls back to req.ip when no bearer token is present so an
  # attacker can't enumerate prefixes by racing through candidates — the
  # 401 still comes from Api::V1::BaseController, but the throttle caps
  # how fast they can probe.
  Rack::Attack.throttle("api/v1", limit: Rack::Attack::API_V1_LIMIT, period: 1.minute) do |req|
    next nil unless req.path.start_with?("/v1/")

    # Phase 7 Task 7.9 follow-up: share regex with Api::V1::BaseController
    # so the throttle's key extraction and the controller's auth check stay
    # in lockstep. The constant is referenced inside the per-request block,
    # so autoload triggers on first /v1/* hit (dev) and is pre-loaded under
    # eager_load (production / test).
    header = req.env["HTTP_AUTHORIZATION"].to_s
    if (m = header.match(Api::V1::BaseController::BEARER_REGEX))
      raw    = m[1].strip
      prefix = raw.split(".", 2).first
      prefix.present? ? "v1:#{prefix}" : "v1:ip:#{req.ip}"
    else
      "v1:ip:#{req.ip}"
    end
  end

  # Path-branched 429 responder (Task 7.15):
  #
  # - /v1/*  → OpenAI-shape JSON envelope so SDK clients can parse it
  #   and back off via the standard Retry-After header.
  # - /session → minimal self-contained HTML page (inline styles so it
  #   renders even if the asset pipeline is wedged). Tells the operator
  #   how long to wait and links back to the sign-in form.
  # - everything else → plain text. Reserved for future throttles.
  #
  # `rack.attack.match_data[:period]` is set by Rack::Attack on a
  # throttled response; we fall back to 60s if a custom rule omits it.
  Rack::Attack.throttled_responder = lambda do |req|
    match_data  = req.env["rack.attack.match_data"] || {}
    retry_after = match_data[:period] ? match_data[:period].to_i : 60

    if req.path.start_with?("/v1/")
      body = JSON.generate(
        error: {
          message: "Too many requests. Retry after #{retry_after} seconds.",
          type:    "rate_limit_error",
          code:    "rate_limited"
        }
      )
      [ 429,
        { "Content-Type" => "application/json", "Retry-After" => retry_after.to_s },
        [ body ] ]
    elsif req.path == "/session"
      body = <<~HTML
        <!doctype html>
        <html lang="en">
          <head>
            <meta charset="utf-8">
            <title>Too many requests — Master of Puppets</title>
            <style>
              body { font-family: system-ui, sans-serif; max-width: 32rem; margin: 5rem auto; padding: 1rem; line-height: 1.5; color: #333; }
              h1 { color: #b00020; }
              code { background: #f4f4f4; padding: 0.1rem 0.3rem; border-radius: 0.2rem; }
            </style>
          </head>
          <body>
            <h1>Too many sign-in attempts</h1>
            <p>You've tried to sign in too many times. Try again in <code>#{retry_after}</code> seconds.</p>
            <p><a href="/session/new">Back to sign in</a></p>
          </body>
        </html>
      HTML
      [ 429,
        { "Content-Type" => "text/html; charset=utf-8", "Retry-After" => retry_after.to_s },
        [ body ] ]
    else
      [ 429,
        { "Content-Type" => "text/plain", "Retry-After" => retry_after.to_s },
        [ "Too many requests. Try again later.\n" ] ]
    end
  end
end
