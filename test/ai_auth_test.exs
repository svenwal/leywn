defmodule Leywn.AIAuthTest do
  use ExUnit.Case, async: true
  import Leywn.AIHelpers

  @path "/llm/openai"

  test "jwt prefix requires a well-formed token" do
    assert post("/ai/jwt" <> @path, chat(), [{"authorization", "Bearer " <> jwt()}]).status == 200

    for headers <- [[], [{"authorization", "Bearer nonsense"}], [{"authorization", "my-key"}]] do
      conn = post("/ai/jwt" <> @path, chat(), headers)
      assert conn.status == 401
      assert header(conn, "www-authenticate") =~ "Bearer"
      assert json(conn)["error"]["type"] == "authentication_error"
    end
  end

  test "key-auth accepts the key wherever a client puts it" do
    for headers <- [
          [{"apikey", "my-key"}],
          [{"x-api-key", "my-key"}],
          [{"api-key", "my-key"}],
          [{"x-goog-api-key", "my-key"}],
          [{"authorization", "Bearer my-key"}]
        ] do
      assert post("/ai/key-auth" <> @path, chat(), headers).status == 200, inspect(headers)
    end

    for name <- ~w(key apikey api_key api-key) do
      assert post("/ai/key-auth#{@path}?#{name}=my-key", chat()).status == 200
    end

    assert post("/ai/key-auth" <> @path, chat()).status == 401
    assert post("/ai/key-auth" <> @path, chat(), [{"apikey", "wrong"}]).status == 401
    assert post("/ai/key-auth#{@path}?key[a]=my-key", chat()).status == 401
  end

  test "every family is protected, and agent cards stay readable" do
    for path <- ~w(/llm/anthropic /llm/gemini /llm/ollama /mcp/2025-06-18 /a2a /agui),
        prefix <- ~w(/ai/jwt /ai/key-auth) do
      assert post(prefix <> path, %{}).status == 401, prefix <> path
    end

    card = json(get("/ai/jwt/a2a/.well-known/agent-card.json"))
    assert card["securitySchemes"]["bearer"]
    assert card["url"] =~ "/ai/jwt/a2a"
  end

  # ---- x402 ------------------------------------------------------------------

  defp challenge(path, headers \\ []) do
    conn = post(path, chat(), headers)
    assert conn.status == 402
    conn |> header("payment-required") |> Base.decode64!() |> Jason.decode!()
  end

  defp payment(accepted, changes \\ %{}) do
    authorization =
      Map.merge(
        %{
          from: "0x" <> String.duplicate("1", 40),
          to: accepted["payTo"],
          value: accepted["amount"],
          validAfter: "0",
          validBefore: "#{System.system_time(:second) + 60}",
          nonce: "0x" <> String.duplicate("2", 64)
        },
        changes
      )

    payload = %{signature: "0x" <> String.duplicate("a", 130), authorization: authorization}

    %{x402Version: 2, accepted: accepted, payload: payload}
    |> Jason.encode!()
    |> Base.encode64()
  end

  test "x402 quotes a price, then accepts a matching payment" do
    path = "/ai/x402" <> @path
    quoted = challenge(path, [{"echo-x402-amount", "25"}])
    assert quoted["x402Version"] == 2
    assert [%{"amount" => "25", "network" => "eip155:84532"} = accepted] = quoted["accepts"]
    assert quoted["resource"]["url"] =~ path

    conn =
      post(path, chat(), [
        {"echo-x402-amount", "25"},
        {"payment-signature", payment(accepted)}
      ])

    assert conn.status == 200
    settled = conn |> header("payment-response") |> Base.decode64!() |> Jason.decode!()
    assert settled["success"]
    assert settled["transaction"] =~ "0x"
  end

  test "x402 refuses payments that do not match" do
    path = "/ai/x402" <> @path
    [accepted] = challenge(path)["accepts"]

    for {changes, reason} <- [
          {%{value: "1"}, "value_mismatch"},
          {%{to: "0x" <> String.duplicate("3", 40)}, "recipient_mismatch"},
          {%{validBefore: "1"}, "valid_before"},
          {%{validAfter: "99999999999"}, "valid_after"}
        ] do
      conn = post(path, chat(), [{"payment-signature", payment(accepted, changes)}])
      assert conn.status == 402
      settled = conn |> header("payment-response") |> Base.decode64!() |> Jason.decode!()
      refute settled["success"]
      assert settled["errorReason"] =~ reason
    end

    other = payment(%{accepted | "amount" => "1"})
    assert post(path, chat(), [{"payment-signature", other}]).status == 402

    for bad <- [
          "not-base64",
          Base.encode64("{}"),
          Base.encode64("[]"),
          String.duplicate("A", 9000)
        ] do
      assert post(path, chat(), [{"payment-signature", bad}]).status == 400
    end

    assert post(path, chat(), [{"echo-x402-amount", "-1"}]).status == 400
  end

  test "x402 plain resource, and no settlement when the call fails" do
    assert get("/ai/x402/resource").status == 402
    assert get("/ai/resource").status == 404

    [accepted] = challenge("/ai/x402" <> @path)["accepts"]
    signed = {"payment-signature", payment(accepted)}
    assert json(get("/ai/x402/resource", [signed]))["paid"]

    conn = post("/ai/x402" <> @path, chat(), [signed, {"echo-status", "500"}])
    assert conn.status == 500
    assert header(conn, "payment-response") == nil
  end
end

defmodule Leywn.AIOpenAPITest do
  use ExUnit.Case, async: true
  import Leywn.AIHelpers

  test "OpenAPI lists every prefix variant and reports the version" do
    spec = json(get("/openapi.json"))
    assert spec["info"]["version"] == "1.2.0"

    for prefix <- ["", "jwt/", "key-auth/", "x402/"] do
      assert spec["paths"]["/ai/#{prefix}llm/openai/v1/chat/completions"]["post"]
    end

    jwt = spec["paths"]["/ai/jwt/agui"]["post"]
    assert jwt["security"] == [%{"leywnAiJwt" => []}]
    assert spec["components"]["securitySchemes"]["leywnAiKey"]
    refute spec["paths"]["/ai/jwt/a2a/.well-known/agent-card.json"]["get"]["security"]
  end

  # Every documented operation must exist: a 404 or 405 would mean the
  # document and the router disagree.
  test "every documented AI operation is routed" do
    paths = json(get("/openapi.json"))["paths"]

    for {"/ai" <> _ = path, operations} <- paths,
        {method, operation} <- operations,
        not String.contains?(path, "2024-11-05") do
      body = get_in(operation, ["requestBody", "content", "application/json", "example"])

      url =
        path
        |> String.replace("{id}", "task-1")
        |> String.replace(~r/\{[a-z]+\}/, "x")

      conn = call(String.to_existing_atom(method), url, body)
      # A refused feature answers 400; an unknown task or route would be 404.
      refute conn.status in [404, 405], "#{method} #{url} -> #{conn.status}"
    end
  end
end

defmodule Leywn.AISlimOpenAPITest do
  use ExUnit.Case, async: true
  import Leywn.AIHelpers

  test "the slim document holds the AI operations of the full one, and only those" do
    full = json(get("/openapi.json"))["paths"]
    slim = json(get("/openapi-ai.json"))

    ai =
      Enum.filter(full, fn {path, _} -> String.starts_with?(path, "/ai/") or path == "/mcp" end)
      |> Map.new()

    assert slim["paths"] == ai
    assert slim["info"]["title"] == "Leywn AI"
    assert Enum.all?(slim["tags"], &(&1["name"] =~ ~r/^(AI|MCP server)/))
    refute Map.has_key?(slim["paths"], "/echo")
  end

  test "the full document lists the mock routes too" do
    paths = json(get("/openapi.json"))["paths"]
    assert paths["/mocks/{mock}/{collection}/{id}"]["patch"]
    assert paths["/openapi-ai.json"]
  end

  test "the slim documentation page points at the slim document" do
    assert get("/docs/ai").resp_body =~ "url: '/openapi-ai.json'"
    assert get("/docs").resp_body =~ "/docs/ai"
    assert get("/docs").resp_body =~ "https://docs.leywn.org"
    assert post("/openapi-ai.json", %{}).status == 404
  end
end
