defmodule Leywn.AI.OpenAPI do
  @moduledoc """
  Adds the `/ai/jwt`, `/ai/key-auth` and `/ai/x402` variants to the OpenAPI
  document. They are derived from the plain `/ai` paths when the document is
  served, so that the four cannot drift apart.
  """

  @variants [
    {"jwt", "AI (JWT)", "leywnAiJwt", "Any well-formed JWT", "401", "Missing or malformed token"},
    {"key-auth", "AI (API key)", "leywnAiKey",
     "Key `my-key` in apikey, x-api-key, api-key, x-goog-api-key, a Bearer token or a key query parameter",
     "401", "Missing or wrong API key"},
    {"x402", "AI (x402)", nil, "Paid through a mock x402 (v2) exchange", "402",
     "Payment required or refused; see the PAYMENT-REQUIRED header"}
  ]

  @doc "The slimmed-down document: the AI endpoints and nothing else."
  def ai_only(spec) do
    spec = expand(spec)

    paths =
      Map.filter(spec["paths"], fn {path, _} ->
        String.starts_with?(path, "/ai/") or path == "/mcp"
      end)

    %{
      "openapi" => spec["openapi"],
      "info" => %{
        "title" => "Leywn AI",
        "version" => spec["info"]["version"],
        "description" =>
          "Mock LLM, MCP, A2A and AG-UI endpoints. Each is also served under `/ai/jwt/…`, `/ai/key-auth/…` and `/ai/x402/…`. " <>
            "Requests are validated strictly unless `LEYWN_STRICT_AI_VALIDATION=false`. The full API is at `/openapi.json`."
      },
      "servers" => spec["servers"],
      "tags" =>
        Enum.filter(spec["tags"], fn tag ->
          String.starts_with?(tag["name"], "AI") or tag["name"] == "MCP server"
        end),
      "paths" => paths,
      "components" => %{
        "securitySchemes" =>
          Map.take(spec["components"]["securitySchemes"], ["leywnAiJwt", "leywnAiKey"])
      }
    }
  end

  def expand(spec) do
    plain = Enum.filter(spec["paths"], fn {path, _} -> String.starts_with?(path, "/ai/") end)

    paths =
      for {prefix, tag, scheme, _, status, description} <- @variants,
          {"/ai/" <> rest, operations} <- plain,
          into: spec["paths"] do
        # Agent cards are public under every prefix.
        public? = String.contains?(rest, "/.well-known/")

        operations =
          Map.new(operations, fn {method, operation} ->
            operation = Map.put(operation, "tags", [tag])

            operation =
              cond do
                public? ->
                  operation

                scheme ->
                  operation
                  |> Map.put("security", [%{scheme => []}])
                  |> put_in(["responses", status], %{"description" => description})

                true ->
                  operation
                  |> Map.update!("parameters", &(&1 ++ payment_parameters()))
                  |> put_in(["responses", status], %{"description" => description})
              end

            {method, operation}
          end)

        {"/ai/#{prefix}/#{rest}", operations}
      end

    paths =
      Map.put(paths, "/ai/x402/resource", %{
        "get" => %{
          "tags" => ["AI (x402)"],
          "summary" => "A paid resource for trying out x402",
          "parameters" => payment_parameters(),
          "responses" => %{
            "200" => %{"description" => "Paid"},
            "402" => %{"description" => "Payment required or refused"}
          }
        }
      })

    tags =
      for {_, tag, _, description, _, _} <- @variants,
          do: %{"name" => tag, "description" => description}

    schemes = %{
      "leywnAiJwt" => %{"type" => "http", "scheme" => "bearer", "bearerFormat" => "JWT"},
      "leywnAiKey" => %{"type" => "apiKey", "in" => "header", "name" => "apikey"}
    }

    spec
    |> Map.put("paths", paths)
    |> Map.update("tags", tags, &(&1 ++ tags))
    |> update_in(["components", "securitySchemes"], &Map.merge(&1 || %{}, schemes))
  end

  defp payment_parameters do
    [
      %{
        "name" => "PAYMENT-SIGNATURE",
        "in" => "header",
        "description" => "Base64 x402 payment payload answering PAYMENT-REQUIRED",
        "schema" => %{"type" => "string"}
      },
      %{
        "name" => "echo-x402-amount",
        "in" => "header",
        "description" => "Price in atomic units (default 10000)",
        "schema" => %{"type" => "string"}
      }
    ]
  end
end
