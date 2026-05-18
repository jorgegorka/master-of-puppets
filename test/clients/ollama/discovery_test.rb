require "test_helper"

module Ollama
  class DiscoveryTest < ActiveSupport::TestCase
    test "probe returns url + model names when /api/tags is reachable" do
      stub_request(:get, "http://localhost:11434/api/tags").to_return(
        status:  200,
        body:    JSON.generate(models: [
          { "name" => "llama3:latest" },
          { "name" => "mistral:7b" }
        ]),
        headers: { "Content-Type" => "application/json" }
      )

      result = Ollama::Discovery.probe

      assert_equal "http://localhost:11434", result[:url]
      assert_equal %w[llama3:latest mistral:7b], result[:models]
    end

    test "probe accepts entries that use 'model' instead of 'name'" do
      stub_request(:get, "http://localhost:11434/api/tags").to_return(
        status:  200,
        body:    JSON.generate(models: [ { "model" => "gemma:2b" } ]),
        headers: { "Content-Type" => "application/json" }
      )

      assert_equal %w[gemma:2b], Ollama::Discovery.probe[:models]
    end

    test "probe returns empty model list when Ollama has no models installed" do
      stub_request(:get, "http://localhost:11434/api/tags").to_return(
        status:  200,
        body:    JSON.generate(models: []),
        headers: { "Content-Type" => "application/json" }
      )

      result = Ollama::Discovery.probe

      assert_equal [], result[:models]
      assert_equal "http://localhost:11434", result[:url]
    end

    test "probe returns nil on connection failure" do
      stub_request(:get, "http://localhost:11434/api/tags")
        .to_raise(Faraday::ConnectionFailed.new("refused"))

      assert_nil Ollama::Discovery.probe
    end

    test "probe returns nil on timeout" do
      stub_request(:get, "http://localhost:11434/api/tags").to_timeout

      assert_nil Ollama::Discovery.probe
    end

    test "probe returns nil on 4xx response" do
      stub_request(:get, "http://localhost:11434/api/tags")
        .to_return(status: 404, body: "not found")

      assert_nil Ollama::Discovery.probe
    end

    test "probe returns nil on 5xx response" do
      stub_request(:get, "http://localhost:11434/api/tags")
        .to_return(status: 502, body: "bad gateway")

      assert_nil Ollama::Discovery.probe
    end

    test "probe returns nil on malformed JSON" do
      stub_request(:get, "http://localhost:11434/api/tags")
        .to_return(status: 200, body: "<<<not json>>>")

      assert_nil Ollama::Discovery.probe
    end

    test "probe honors a custom url" do
      stub_request(:get, "http://ollama.internal:11434/api/tags").to_return(
        status:  200,
        body:    JSON.generate(models: [ { "name" => "phi3" } ]),
        headers: { "Content-Type" => "application/json" }
      )

      result = Ollama::Discovery.probe(url: "http://ollama.internal:11434")

      assert_equal "http://ollama.internal:11434", result[:url]
      assert_equal %w[phi3], result[:models]
    end
  end
end
