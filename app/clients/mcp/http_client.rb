require "faraday"

module Mcp
  # JSON-RPC over HTTP client for MCP servers. SSRF-guarded; bearer / basic
  # auth materializes from the (encrypted) auth_payload at request time —
  # never logged. Bubble Faraday + JSON errors up to the caller; McpServer
  # and McpTool both rescue them into the right shape (status flip /
  # Tool::Result.failure).
  class HttpClient
    DEFAULT_TIMEOUT     = Integer(ENV.fetch("MOP_MCP_HTTP_TIMEOUT", 10))
    MAX_RESPONSE_BYTES  = Integer(ENV.fetch("MOP_MCP_MAX_RESPONSE_BYTES", 4 * 1024 * 1024))

    # Raised mid-stream once the running byte total crosses MAX_RESPONSE_BYTES,
    # so a slow-drip server can't keep us buffering up to the read-timeout
    # window. Caught in json_rpc and re-raised as the familiar RuntimeError so
    # callers see the same "response too large" shape regardless of which guard
    # tripped (incremental vs. post-hoc).
    class ResponseTooLarge < StandardError; end

    def initialize(server)
      @server    = server
      @pinned_ip = OutboundGuard.allowed!(server.url)
      @conn      = build_connection
    end

    def list_tools
      json_rpc("tools/list").fetch("tools", []).map do |t|
        {
          name: t.fetch("name"),
          description: t["description"].to_s,
          input_schema: t["inputSchema"] || t["input_schema"] || {}
        }
      end
    end

    def call_tool(name, input)
      result = json_rpc("tools/call", name: name, arguments: input)
      # The MCP protocol returns content blocks; tests/callers want a string,
      # so collapse them into a single payload while preserving structure if
      # it's already a string.
      case result
      when Hash    then result["content"] || result.to_json
      when Array   then result.map { |b| b["text"] || b.to_json }.join("\n")
      else result.to_s
      end
    end

    def ping
      json_rpc("ping")
      true
    end

    private

    def build_connection
      pinned_ip = @pinned_ip
      Faraday.new(url: @server.url) do |f|
        f.request :json
        # NB: no `f.response :json` — we stream the body via req.options.on_data
        # (to enforce MAX_RESPONSE_BYTES incrementally) and JSON.parse the
        # accumulated buffer ourselves in json_rpc. The response middleware
        # would only see the empty/streamed body and double-parse.
        f.options.timeout      = DEFAULT_TIMEOUT
        f.options.open_timeout = DEFAULT_TIMEOUT
        f.headers["User-Agent"] = "master-of-puppets/phase-4"
        apply_auth(f)
        # Pin to the IP we already vetted in OutboundGuard so Net::HTTP can't
        # re-resolve to a different (e.g. 169.254.169.254) record between the
        # check and the connect. Hostname is preserved for SNI and certificate
        # verification.
        #
        # FRAGILE: the pin is bound to *this* @conn's adapter only. Any
        # future middleware that bypasses the configured adapter — redirect
        # following, retry-with-different-host, manual per-call connection
        # overrides — would silently lose the pin and re-open the TOCTOU
        # window. If you add redirect/retry middleware to this client, also
        # re-vet the new URL through OutboundGuard.allowed! and re-pin, OR
        # switch to a "rewrite URL to literal IP, set Host: header (and SNI
        # for HTTPS)" scheme so the pin lives in the request itself.
        f.adapter :net_http do |http|
          http.ipaddr = pinned_ip if pinned_ip
        end
      end
    end

    def apply_auth(faraday)
      case @server.auth_type
      when "bearer"
        token = @server.auth_credentials["token"]
        faraday.request :authorization, "Bearer", token if token.present?
      when "basic"
        creds = @server.auth_credentials
        faraday.request :authorization, :basic, creds["username"], creds["password"]
      end
    end

    def json_rpc(method, params = {})
      payload  = { jsonrpc: "2.0", id: SecureRandom.hex(4), method: method, params: params }
      buffer   = String.new(encoding: Encoding::BINARY)

      # Defense against a hostile or misconfigured MCP server returning a huge
      # body. We stream the response and enforce the byte cap *incrementally*
      # via on_data: a slow-drip server that under-reports (or omits)
      # Content-Length can no longer keep us buffering all the way to the read
      # timeout — the moment the running total crosses MAX_RESPONSE_BYTES we
      # raise and tear the connection down. The Content-Length advisory below
      # still short-circuits a server that *announces* an oversized body before
      # we read a single chunk.
      response = @conn.post("") do |req|
        req.body = payload
        req.options.on_data = lambda do |chunk, overall_size, _env|
          buffer << chunk.b
          if overall_size > MAX_RESPONSE_BYTES
            raise ResponseTooLarge, "MCP #{method} response too large: streamed #{overall_size} bytes (cap #{MAX_RESPONSE_BYTES})"
          end
        end
      end
      raise "MCP #{method} HTTP #{response.status}" unless response.success?

      declared = response.headers["content-length"]&.to_i
      if declared && declared > MAX_RESPONSE_BYTES
        raise "MCP #{method} response too large: declared #{declared} bytes (cap #{MAX_RESPONSE_BYTES})"
      end
      if buffer.bytesize > MAX_RESPONSE_BYTES
        raise "MCP #{method} response too large: #{buffer.bytesize} bytes (cap #{MAX_RESPONSE_BYTES})"
      end

      parsed = parse_body(buffer)
      raise "MCP #{method} error: #{parsed['error']}" if parsed.is_a?(Hash) && parsed["error"]

      parsed.is_a?(Hash) ? parsed["result"] : parsed
    rescue ResponseTooLarge => e
      # Surface the same RuntimeError shape callers already rescue, regardless
      # of which guard (incremental vs. declared/post-hoc) tripped.
      raise e.message
    end

    def parse_body(buffer)
      return {} if buffer.empty?
      JSON.parse(buffer.force_encoding(Encoding::UTF_8))
    rescue JSON::ParserError
      buffer
    end
  end
end
