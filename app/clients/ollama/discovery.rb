require "faraday"

module Ollama
  # Probes localhost:11434/api/tags. If reachable, returns the list of
  # installed model names. Used by Settings::Providers#index to surface
  # an auto-detected Ollama install for one-click adoption.
  #
  # NEVER raises — every failure path returns nil so callers can treat
  # absence and unreachability identically ("not detected"). The probe
  # timeout is intentionally tight (1s default) since this runs inline
  # on every providers#index render.
  module Discovery
    DEFAULT_URL = "http://localhost:11434".freeze
    PROBE_TIMEOUT_SECONDS = Integer(ENV.fetch("MOP_OLLAMA_DISCOVERY_TIMEOUT", 1))

    module_function

    # Returns { url:, models: [name, ...] } if reachable, nil otherwise.
    def probe(url: DEFAULT_URL)
      conn = Faraday.new(url: url) do |f|
        f.options.timeout      = PROBE_TIMEOUT_SECONDS
        f.options.open_timeout = PROBE_TIMEOUT_SECONDS
        f.adapter Faraday.default_adapter
      end
      response = conn.get("/api/tags")
      return nil unless response.success?

      body = JSON.parse(response.body)
      models = Array(body["models"]).filter_map { |m| m["name"] || m["model"] }
      { url: url, models: models }
    rescue StandardError
      nil
    end
  end
end
