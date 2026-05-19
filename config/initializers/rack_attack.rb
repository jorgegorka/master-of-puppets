# Throttles for `/session` (sign-in brute-force) and `/v1/*` (API flood).
# Backed by Rails.cache (Solid Cache) in production so we don't need Redis;
# in test we explicitly install a per-process MemoryStore because
# `config.cache_store = :null_store` in test env would otherwise never
# increment a counter and every throttle would be a no-op.
#
# Phase 7 § 7.9. The path-branched (HTML for /session, JSON for /v1/*)
# responder lands in Task 7.15 — for now we ship plain 429.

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

  # Default responder: plain-text 429. Task 7.15 replaces this with a
  # path-branched responder (HTML flash for /session, OpenAI-shape JSON
  # for /v1/*).
  Rack::Attack.throttled_responder = ->(_req) {
    [ 429, { "Content-Type" => "text/plain" }, [ "Too many requests. Try again later.\n" ] ]
  }
end
