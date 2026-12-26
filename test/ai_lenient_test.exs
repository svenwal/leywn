defmodule Leywn.AILenientTest do
  # Changes the environment, so it cannot run alongside the strict tests.
  use ExUnit.Case, async: false
  import Leywn.AIHelpers

  setup do
    System.put_env("LEYWN_STRICT_AI_VALIDATION", "false")
    on_exit(fn -> System.delete_env("LEYWN_STRICT_AI_VALIDATION") end)
  end

  test "non-compliant and unreadable requests are answered" do
    for path <- [
          "/ai/llm/openai",
          "/ai/llm/openai/v1/responses",
          "/ai/llm/openai/v1/embeddings",
          "/ai/llm/openai/v1/images/generations",
          "/ai/llm/anthropic",
          "/ai/llm/gemini",
          "/ai/llm/ollama",
          "/ai/llm/mistral",
          "/ai/agui"
        ],
        body <- ["{}", "[1]", "\"x\"", "not json", ~s({"messages":5,"input":{},"n":"a"})] do
      assert post(path, body).status == 200, "#{path} #{body}"
    end

    assert post("/ai/mcp/2025-11-25", %{method: "tools/list", id: 1}).status == 200
    assert post("/ai/a2a", %{method: "SendMessage", id: 1}).status == 200
  end

  test "limits and authentication still apply" do
    assert post("/ai/llm/openai", String.duplicate("a", 300_000)).status == 413
    assert post("/ai/llm/openai", "{}", [{"echo-latency", "99999"}]).status == 400
    assert post("/ai/key-auth/llm/openai", "{}").status == 401
  end
end
