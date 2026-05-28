require "test_helper"

module OpenaiCompat
  class ModelInferenceTest < ActiveSupport::TestCase
    test "gpt-* models route to openai" do
      assert_equal "openai", ModelInference.infer_provider("gpt-4o")
      assert_equal "openai", ModelInference.infer_provider("gpt-4o-mini")
      assert_equal "openai", ModelInference.infer_provider("gpt-3.5-turbo")
    end

    test "chatgpt-* models route to openai" do
      assert_equal "openai", ModelInference.infer_provider("chatgpt-4o-latest")
    end

    test "o-series reasoning models route to openai" do
      assert_equal "openai", ModelInference.infer_provider("o1-preview")
      assert_equal "openai", ModelInference.infer_provider("o3-mini")
      assert_equal "openai", ModelInference.infer_provider("o4-mini")
    end

    test "claude-* models route to anthropic" do
      assert_equal "anthropic", ModelInference.infer_provider("claude-opus-4-7")
      assert_equal "anthropic", ModelInference.infer_provider("claude-3-5-sonnet-latest")
    end

    test "ollama-prefix models route to ollama" do
      assert_equal "ollama", ModelInference.infer_provider("llama3")
      assert_equal "ollama", ModelInference.infer_provider("mistral")
      assert_equal "ollama", ModelInference.infer_provider("codellama")
      assert_equal "ollama", ModelInference.infer_provider("qwen2.5")
      assert_equal "ollama", ModelInference.infer_provider("gemma2")
      assert_equal "ollama", ModelInference.infer_provider("phi3")
    end

    test "any model with a colon-tag routes to ollama (e.g. llama3:8b)" do
      assert_equal "ollama", ModelInference.infer_provider("llama3:8b")
      assert_equal "ollama", ModelInference.infer_provider("weirdvendor/something:latest")
    end

    test "openai fine-tunes (ft: prefix, colon-bearing) route to openai, not ollama" do
      assert_equal "openai", ModelInference.infer_provider("ft:gpt-4o:my-org::abc123")
      assert_equal "openai", ModelInference.infer_provider("ft:gpt-4o-2024-08-06:acme::xyz")
      assert_equal "openai", ModelInference.infer_provider("ft:gpt-3.5-turbo:org::id")
    end

    test "anthropic-base fine-tunes route to anthropic even with colons" do
      assert_equal "anthropic", ModelInference.infer_provider("ft:claude-3-5-sonnet:org::id")
    end

    test "unknown models fall through to the openai default" do
      assert_equal "openai", ModelInference.infer_provider("weirdmodel")
      assert_equal "openai", ModelInference.infer_provider("custom-thing-no-prefix")
    end
  end
end
