defmodule Leywn.AI do
  @moduledoc """
  Entry point for the AI protocol mocks under `/ai`.

  Every protocol handler is a function from a request map to a reply value;
  authentication, payment, input limits, latency, forced errors and the actual
  writing of the response all happen here, so they behave the same for all of
  them. These protocols define their own wire formats, so there is no XML
  content negotiation under `/ai`.

  Replies:

    * `{:json, status, data}` / `{:json, status, data, headers}`
    * `{:sse, [{event_name | nil, map | binary}]}`
    * `{:ndjson, [map]}`
    * `{:empty, status}`
    * `{:error, status, message}` — rendered in the protocol's error format
    * `{:stream, fun}` — `fun.(conn)` takes over the connection
  """

  import Plug.Conn

  alias Leywn.AI.{A2A, AGUI, Anthropic, Gemini, Input, MCP, Ollama, OpenAI, X402}

  @providers %{
    "openai" => :openai,
    "azure" => :azure,
    "mistral" => :mistral,
    "anthropic" => :anthropic,
    "gemini" => :gemini,
    "ollama" => :ollama
  }

  @modes %{"jwt" => :jwt, "key-auth" => :key, "x402" => :x402}

  @max_json_depth 64
  @invalid_json "Request body is not valid JSON"

  def max_body_bytes, do: Input.int_env("LEYWN_AI_MAX_BODY_BYTES", 262_144)

  def strict?, do: System.get_env("LEYWN_STRICT_AI_VALIDATION") != "false"

  def handle(conn, segments) do
    {mode, segments} = split_mode(segments)
    {family, rest} = split_family(segments)
    conn = fetch_query_params(conn)

    case run(conn, mode, family, rest) do
      {conn, req, reply} -> deliver(conn, req, family, reply)
    end
  end

  @doc "Leywn's own MCP server at `/mcp`: the same plumbing, without the mock controls."
  def server(conn) do
    req = conn |> request(:open, :mcp, []) |> Map.put(:server, :leywn)

    case read_json(conn, req) do
      {:ok, conn, req} -> deliver(conn, req, :mcp, MCP.serve(req))
      error -> deliver(conn, req, :mcp, error)
    end
  end

  defp split_mode([first | rest]) when is_map_key(@modes, first), do: {@modes[first], rest}
  defp split_mode(segments), do: {:open, segments}

  defp split_family(["llm", provider | rest]) when is_map_key(@providers, provider),
    do: {@providers[provider], rest}

  defp split_family(["mcp" | rest]), do: {:mcp, rest}
  defp split_family(["a2a" | rest]), do: {:a2a, rest}
  defp split_family(["agui" | rest]), do: {:agui, rest}
  # A plain paid resource, so that x402 can be shown without any AI protocol.
  defp split_family(["resource"]), do: {:resource, []}
  defp split_family(_), do: {:unknown, []}

  # The request map is built in stages; a failed stage short-circuits with a
  # reply, using whatever is already known to format the error.
  defp run(conn, mode, family, rest) do
    req = request(conn, mode, family, rest)

    with :ok <- known(family, mode),
         {:ok, req} <- authorize(conn, req),
         {:ok, req} <- Input.controls(conn, req),
         {:ok, conn, req} <- read_json(conn, req) do
      {conn, req, dispatch(req)}
    else
      {:error, _, _} = error -> {conn, req, error}
      {:error, _, _, _} = error -> {conn, req, error}
    end
  end

  defp request(conn, mode, family, rest) do
    %{
      conn: conn,
      mode: mode,
      family: family,
      server: :mock,
      path: rest,
      method: conn.method,
      strict: strict?(),
      json: nil,
      raw: "",
      echo: %{},
      latency: nil,
      force_status: nil,
      payment: nil
    }
  end

  defp known(:unknown, _mode), do: {:error, 404, "Unknown AI endpoint"}
  defp known(:resource, mode) when mode != :x402, do: {:error, 404, "Unknown AI endpoint"}
  defp known(_, _), do: :ok

  defp dispatch(%{family: family} = req) when family in [:openai, :azure, :mistral],
    do: OpenAI.handle(req)

  defp dispatch(%{family: :anthropic} = req), do: Anthropic.handle(req)
  defp dispatch(%{family: :gemini} = req), do: Gemini.handle(req)
  defp dispatch(%{family: :ollama} = req), do: Ollama.handle(req)
  defp dispatch(%{family: :mcp} = req), do: MCP.handle(req)
  defp dispatch(%{family: :a2a} = req), do: A2A.handle(req)
  defp dispatch(%{family: :agui} = req), do: AGUI.handle(req)

  defp dispatch(%{family: :resource} = req),
    do: {:json, 200, %{paid: true, message: Input.text(req)}}

  # ---- Authentication and payment -------------------------------------------

  # Agent cards are how a client learns which credentials an agent wants, so
  # they stay readable without any.
  defp authorize(_conn, %{family: :a2a, path: [".well-known", _]} = req), do: {:ok, req}

  defp authorize(_conn, %{mode: :open} = req), do: {:ok, req}

  defp authorize(conn, %{mode: :jwt} = req) do
    case Leywn.Auth.check_jwt(conn) do
      {:ok, _} ->
        {:ok, req}

      _ ->
        {:error, 401, "A well-formed JWT is required as Authorization: Bearer <token>",
         [{"www-authenticate", ~s(Bearer realm="Leywn")}]}
    end
  end

  defp authorize(conn, %{mode: :key} = req) do
    if Enum.any?(presented_keys(conn), &valid_key?/1) do
      {:ok, req}
    else
      {:error, 401, "Missing or invalid API key",
       [{"www-authenticate", ~s(Bearer realm="Leywn")}]}
    end
  end

  defp authorize(conn, %{mode: :x402} = req) do
    case X402.check(conn) do
      {:ok, payment} -> {:ok, %{req | payment: payment}}
      {:error, _, _, _} = error -> error
    end
  end

  # Every place a client library is known to put an API key.
  defp presented_keys(conn) do
    headers =
      for name <- ~w(apikey x-api-key api-key x-goog-api-key),
          value <- get_req_header(conn, name),
          do: value

    bearer =
      for value <- get_req_header(conn, "authorization"),
          [scheme, key] <- [String.split(value, " ", parts: 2)],
          String.downcase(scheme) == "bearer",
          do: String.trim(key)

    query =
      for name <- ~w(key apikey api_key api-key),
          value = conn.query_params[name],
          is_binary(value),
          do: value

    headers ++ bearer ++ query
  end

  defp valid_key?(key),
    do: :crypto.hash_equals(:crypto.hash(:sha256, key), :crypto.hash(:sha256, "my-key"))

  # ---- Body ------------------------------------------------------------------

  defp read_json(conn, %{method: method} = req) when method in ~w(POST PUT PATCH) do
    max = max_body_bytes()

    case read_body(conn, length: max, read_length: 65_536) do
      {:ok, raw, conn} -> decode(conn, %{req | raw: raw})
      {:more, _, _} -> {:error, 413, "Request body exceeds #{max} bytes"}
      {:error, _} -> {:error, 400, "Could not read the request body"}
    end
  end

  defp read_json(conn, req), do: {:ok, conn, req}

  defp decode(conn, req) do
    content_type = conn |> get_req_header("content-type") |> List.first() || ""

    cond do
      req.strict and not String.contains?(String.downcase(content_type), "json") ->
        {:error, 415, "Content-Type must be application/json"}

      true ->
        case Jason.decode(req.raw) do
          {:ok, json} ->
            if Leywn.Shape.deeper_than?(json, @max_json_depth),
              do: {:error, 422, "JSON is nested deeper than #{@max_json_depth} levels"},
              else: {:ok, conn, %{req | json: json}}

          {:error, _} ->
            if req.strict,
              do: {:error, 400, @invalid_json},
              else: {:ok, conn, req}
        end
    end
  end

  # ---- Delivery --------------------------------------------------------------

  defp deliver(conn, req, family, reply) do
    failed? = failure?(reply)

    # Latency and forced errors apply to requests that would otherwise succeed,
    # so a broken request is still reported as broken, and at once.
    case (not failed? && wait(req.latency)) || :ok do
      :busy ->
        conn
        |> put_resp_header("retry-after", "1")
        |> write(req, family, {:error, 503, "Too many requests are already being delayed"})

      _ ->
        cond do
          not failed? and req.force_status != nil ->
            status = req.force_status

            conn
            |> retry_after(status)
            |> write(req, family, {:error, status, "Simulated error requested by echo-status"})

          not failed? and req.payment != nil ->
            conn |> X402.settle(req.payment) |> write(req, family, reply)

          true ->
            write(conn, req, family, reply)
        end
    end
  end

  defp failure?({:error, _, _}), do: true
  defp failure?({:error, _, _, _}), do: true
  defp failure?({:json, status, _}), do: status >= 400
  defp failure?({:json, _, %{error: _}, _}), do: true
  defp failure?(_), do: false

  defp wait(nil), do: :ok

  defp wait({low, high}) do
    ms = low + :rand.uniform(high - low + 1) - 1
    Leywn.Sleepers.sleep(ms)
  end

  defp retry_after(conn, status) when status in [429, 503, 529],
    do: put_resp_header(conn, "retry-after", "1")

  defp retry_after(conn, _), do: conn

  defp write(conn, req, family, {:error, status, message}),
    do: write(conn, req, family, {:error, status, message, []})

  defp write(conn, req, family, {:error, status, message, headers}) do
    body = error_body(family, req, status, message)
    write(conn, req, family, {:json, status, body, headers})
  end

  defp write(conn, req, family, {:json, status, data}),
    do: write(conn, req, family, {:json, status, data, []})

  defp write(conn, _req, _family, {:json, status, data, headers}) do
    conn
    |> put_headers(headers)
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(data, pretty: true))
  end

  defp write(conn, _req, _family, {:empty, status}), do: send_resp(conn, status, "")

  defp write(conn, _req, _family, {:stream, fun}), do: fun.(conn)

  defp write(conn, _req, _family, {:sse, events}),
    do: stream(conn, "text/event-stream", Enum.map(events, &sse_event/1))

  defp write(conn, _req, _family, {:ndjson, lines}),
    do: stream(conn, "application/x-ndjson", Enum.map(lines, &(Jason.encode!(&1) <> "\n")))

  defp put_headers(conn, headers),
    do: Enum.reduce(headers, conn, fn {k, v}, conn -> put_resp_header(conn, k, v) end)

  @doc false
  def sse_event({name, data}) do
    data = if is_binary(data), do: data, else: Jason.encode!(data)
    event = if name, do: "event: #{name}\n", else: ""
    event <> "data: " <> data <> "\n\n"
  end

  defp stream(conn, content_type, chunks) do
    conn =
      conn
      |> put_resp_content_type(content_type)
      |> put_resp_header("cache-control", "no-cache")
      |> put_resp_header("x-accel-buffering", "no")
      |> send_chunked(200)

    Enum.reduce_while(chunks, conn, fn data, conn ->
      case chunk(conn, data) do
        {:ok, conn} -> {:cont, conn}
        {:error, _} -> {:halt, conn}
      end
    end)
  end

  # ---- Error formats ---------------------------------------------------------

  defp error_body(:anthropic, _req, status, message) do
    type =
      case status do
        401 -> "authentication_error"
        402 -> "billing_error"
        403 -> "permission_error"
        404 -> "not_found_error"
        413 -> "request_too_large"
        429 -> "rate_limit_error"
        529 -> "overloaded_error"
        s when s >= 500 -> "api_error"
        _ -> "invalid_request_error"
      end

    %{type: "error", error: %{type: type, message: message}, request_id: Input.id("req_")}
  end

  defp error_body(:gemini, _req, status, message) do
    name =
      case status do
        401 -> "UNAUTHENTICATED"
        403 -> "PERMISSION_DENIED"
        404 -> "NOT_FOUND"
        429 -> "RESOURCE_EXHAUSTED"
        503 -> "UNAVAILABLE"
        s when s >= 500 -> "INTERNAL"
        _ -> "INVALID_ARGUMENT"
      end

    %{error: %{code: status, message: message, status: name}}
  end

  defp error_body(:ollama, _req, _status, message), do: %{error: message}

  defp error_body(:mistral, _req, status, message),
    do: %{object: "error", message: message, type: openai_type(status), param: nil, code: status}

  defp error_body(family, req, status, message) when family in [:mcp, :a2a] do
    code =
      cond do
        message == @invalid_json -> -32700
        status >= 500 -> -32603
        true -> -32600
      end

    id = if is_map(req.json), do: req.json["id"]
    %{jsonrpc: "2.0", id: id, error: %{code: code, message: message}}
  end

  defp error_body(family, _req, status, message) when family in [:openai, :azure],
    do: %{error: %{message: message, type: openai_type(status), param: nil, code: nil}}

  defp error_body(_, _req, status, message), do: %{error: message, status: status}

  defp openai_type(401), do: "authentication_error"
  defp openai_type(403), do: "permission_error"
  defp openai_type(429), do: "rate_limit_error"
  defp openai_type(s) when s >= 500, do: "server_error"
  defp openai_type(_), do: "invalid_request_error"
end
