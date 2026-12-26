defmodule Leywn.AI.MCP do
  @moduledoc """
  Model Context Protocol servers, one per protocol revision under
  `/ai/mcp/{version}`.

    * `2024-11-05` — HTTP+SSE transport: `GET` opens the stream, `POST` to the
      announced endpoint, answers arrive on the stream
    * `2025-03-26`, `2025-06-18`, `2025-11-25` — Streamable HTTP, stateless
    * `2026-07-28` — no handshake; every request carries its own metadata

  Tools, resources and prompts are fixed unless the caller names them with the
  `echo-tools`, `echo-resources` and `echo-prompts` headers.
  """

  import Plug.Conn
  alias Leywn.AI
  alias Leywn.AI.Input
  alias Leywn.MCPServer

  @legacy "2024-11-05"
  @stateless "2026-07-28"
  @streamable ~w(2025-03-26 2025-06-18 2025-11-25)
  @versions [@legacy] ++ @streamable ++ [@stateless]
  @batching ~w(2024-11-05 2025-03-26)
  @max_batch 20
  @max_queue 100

  def versions, do: @versions

  def handle(%{path: []} = req) do
    if req.method == "GET",
      do: {:json, 200, %{versions: @versions}},
      else: {:error, 405, "Use /ai/mcp/{version}"}
  end

  def handle(%{path: [version | rest]} = req) when version in @versions do
    case {version, req.method, rest} do
      {@legacy, "GET", path} when path in [[], ["sse"]] -> open_stream(req)
      {@legacy, "POST", ["messages"]} -> legacy_post(req)
      {_, "POST", []} when version != @legacy -> streamable(req, version)
      {_, _, []} -> {:error, 405, "Method not allowed", [{"allow", "POST"}]}
      _ -> {:error, 404, "Unknown endpoint"}
    end
  end

  def handle(_),
    do: {:error, 404, "Unsupported MCP version. Supported: #{Enum.join(@versions, ", ")}"}

  # ---- Leywn's own server ----------------------------------------------------

  @doc """
  One endpoint for every current revision: the version is taken from the
  request's `_meta`, the `initialize` parameters or the version header.
  """
  def serve(%{method: "POST"} = req) do
    case negotiate(req) do
      {:ok, version} -> streamable(req, version)
      :unsupported -> {:error, 400, "Unsupported MCP-Protocol-Version"}
    end
  end

  def serve(_), do: {:error, 405, "Method not allowed", [{"allow", "POST"}]}

  defp negotiate(%{json: json} = req) do
    params = Input.get(json, "params")
    header = req.conn |> get_req_header("mcp-protocol-version") |> List.first()

    cond do
      Input.get(Input.get(params, "_meta"), "io.modelcontextprotocol/protocolVersion") ->
        {:ok, @stateless}

      Input.get(json, "method") == "initialize" ->
        requested = Input.get(params, "protocolVersion")
        {:ok, if(requested in @streamable, do: requested, else: List.last(@streamable))}

      header == nil ->
        {:ok, "2025-03-26"}

      header in @streamable or header == @stateless ->
        {:ok, header}

      true ->
        :unsupported
    end
  end

  # ---- Streamable HTTP -------------------------------------------------------

  defp streamable(req, version) do
    with :ok <- accept(req), do: messages(req, version)
  end

  defp accept(%{strict: false}), do: :ok

  defp accept(req) do
    accept = req.conn |> get_req_header("accept") |> Enum.join(",")

    if accept =~ "application/json" and accept =~ "text/event-stream",
      do: :ok,
      else: {:error, 406, "Accept must list application/json and text/event-stream"}
  end

  defp messages(%{json: batch} = req, version) when is_list(batch) do
    cond do
      req.strict and version not in @batching ->
        {:error, 400, "Batched requests are not part of #{version}"}

      batch == [] or length(batch) > @max_batch ->
        {:error, 400, "A batch holds 1 to #{@max_batch} messages"}

      true ->
        answers =
          batch
          |> Enum.map(&message(req, version, &1))
          |> Enum.flat_map(fn
            {:json, _, body} -> [body]
            _ -> []
          end)

        if answers == [], do: {:empty, 202}, else: {:json, 200, answers}
    end
  end

  defp messages(req, version), do: message(req, version, req.json)

  # ---- One JSON-RPC message --------------------------------------------------

  defp message(req, version, %{"method" => method} = msg) when is_binary(method) do
    cond do
      req.strict and msg["jsonrpc"] != "2.0" ->
        rpc_error(msg["id"], -32600, "jsonrpc must be \"2.0\"")

      not Map.has_key?(msg, "id") ->
        {:empty, 202}

      req.strict and not (is_binary(msg["id"]) or is_integer(msg["id"])) ->
        rpc_error(nil, -32600, "id must be a string or an integer")

      req.strict and Map.has_key?(msg, "params") and not is_map(msg["params"]) ->
        rpc_error(msg["id"], -32602, "params must be an object")

      true ->
        params = if is_map(msg["params"]), do: msg["params"], else: %{}

        with :ok <- version_checks(req, version, msg["id"], method, params) do
          case call(req, version, method, params) do
            {:ok, result} ->
              {:json, 200, %{jsonrpc: "2.0", id: msg["id"], result: result}}

            {:error, code, text} ->
              status = if version == @stateless and code == -32601, do: 404, else: 200
              rpc_error(msg["id"], code, text, status)

            {:subscribe, filter} ->
              subscribe(msg["id"], filter)
          end
        end
    end
  end

  # A response from the client (to a server request) needs no answer.
  defp message(_req, _version, %{"id" => _, "result" => _}), do: {:empty, 202}
  defp message(_req, _version, _), do: rpc_error(nil, -32600, "Not a JSON-RPC message")

  defp rpc_error(id, code, message, status \\ 200, data \\ nil) do
    error = %{code: code, message: message}
    error = if data, do: Map.put(error, :data, data), else: error
    {:json, status, %{jsonrpc: "2.0", id: id, error: error}}
  end

  # ---- Version-specific requirements -----------------------------------------

  defp version_checks(%{strict: false}, _, _, _, _), do: :ok

  defp version_checks(req, version, id, method, params) when version == @stateless do
    meta = if is_map(params["_meta"]), do: params["_meta"], else: %{}
    requested = meta["io.modelcontextprotocol/protocolVersion"]
    header = header(req, "mcp-protocol-version")

    cond do
      not is_binary(requested) or
          not is_map(meta["io.modelcontextprotocol/clientCapabilities"]) ->
        rpc_error(
          id,
          -32602,
          "params._meta must carry io.modelcontextprotocol/protocolVersion and clientCapabilities",
          400
        )

      header != requested ->
        rpc_error(id, -32020, "MCP-Protocol-Version header does not match _meta", 400)

      requested != @stateless ->
        rpc_error(id, -32022, "Unsupported protocol version", 400, %{
          supported: [@stateless],
          requested: String.slice(requested, 0, 64)
        })

      header(req, "mcp-method") != method ->
        rpc_error(id, -32020, "Mcp-Method header does not match the request method", 400)

      not name_header_ok?(req, method, params) ->
        rpc_error(id, -32020, "Mcp-Name header does not match the request parameters", 400)

      true ->
        :ok
    end
  end

  # From 2025-06-18 on, every request after initialize names the revision.
  defp version_checks(req, version, id, method, _params)
       when version in ["2025-06-18", "2025-11-25"] and method != "initialize" do
    if header(req, "mcp-protocol-version") == version,
      do: :ok,
      else: rpc_error(id, -32600, "MCP-Protocol-Version header must be #{version}", 400)
  end

  defp version_checks(_, _, _, _, _), do: :ok

  defp header(req, name), do: req.conn |> get_req_header(name) |> List.first()

  defp name_header_ok?(req, method, params) do
    field =
      case method do
        "resources/read" -> "uri"
        m when m in ["tools/call", "prompts/get"] -> "name"
        _ -> nil
      end

    field == nil or decode_header(header(req, "mcp-name")) == params[field]
  end

  defp decode_header("=?base64?" <> rest = value) do
    with true <- String.ends_with?(rest, "?="),
         {:ok, decoded} <- Base.decode64(String.replace_suffix(rest, "?=", "")) do
      decoded
    else
      _ -> value
    end
  end

  defp decode_header(value), do: value

  # ---- Methods ---------------------------------------------------------------

  defp capabilities(%{server: :leywn}), do: %{tools: %{}}
  defp capabilities(_), do: %{tools: %{}, resources: %{}, prompts: %{}, completions: %{}}

  defp instructions(%{server: :leywn}), do: MCPServer.instructions()
  defp instructions(_), do: "Leywn mock MCP server. All answers are canned."
  defp server_info, do: %{name: "leywn", version: to_string(Application.spec(:leywn, :vsn))}

  defp call(req, version, method, params) do
    result = method(req, version, method, params)

    case result do
      {:ok, body} when version == @stateless ->
        meta = %{"io.modelcontextprotocol/serverInfo" => server_info()}
        body = Map.merge(body, %{resultType: "complete", _meta: meta})

        body =
          if method in ~w(server/discover tools/list prompts/list resources/list
                          resources/read resources/templates/list),
            do: Map.merge(body, %{ttlMs: 0, cacheScope: "private"}),
            else: body

        {:ok, body}

      other ->
        other
    end
  end

  defp method(req, version, "initialize", params) when version != @stateless do
    with :ok <-
           Input.validate(req, params, [
             {"protocolVersion", :required, :string},
             {"capabilities", :required, :object},
             {"clientInfo", :required,
              {:object, [{"name", :required, :string}, {"version", :required, :string}]}}
           ])
           |> invalid_params() do
      {:ok,
       %{
         protocolVersion: version,
         capabilities: capabilities(req),
         serverInfo: server_info(),
         instructions: instructions(req)
       }}
    end
  end

  defp method(req, @stateless, "server/discover", _) do
    {:ok, %{supportedVersions: [@stateless], capabilities: capabilities(req)}}
  end

  defp method(_req, @stateless, "subscriptions/listen", params) do
    case params["notifications"] do
      filter when is_map(filter) -> {:subscribe, filter}
      _ -> {:error, -32602, "params.notifications is required"}
    end
  end

  defp method(_req, version, name, _)
       when version != @stateless and name in ["ping", "logging/setLevel"],
       do: {:ok, %{}}

  defp method(%{server: :leywn}, _, "tools/list", _), do: {:ok, %{tools: MCPServer.tools()}}

  defp method(%{server: :leywn} = req, _, "tools/call", params) do
    case MCPServer.call(req.conn, params["name"], params["arguments"]) do
      {:ok, result} -> {:ok, result}
      :unknown -> {:error, -32602, "Unknown tool"}
    end
  end

  # Only tools are offered, so nothing further exists on the real server.
  defp method(%{server: :leywn}, _, name, _)
       when name not in ["initialize", "ping"],
       do: {:error, -32601, "Method not found"}

  defp method(req, _, "tools/list", _) do
    tools =
      for name <- tool_names(req) do
        %{
          name: name,
          description: "Leywn mock tool #{name}",
          inputSchema: %{type: "object", properties: %{message: %{type: "string"}}}
        }
      end

    {:ok, %{tools: tools}}
  end

  defp method(req, _, "tools/call", params) do
    name = params["name"]
    arguments = params["arguments"]

    cond do
      req.strict and not (is_binary(name) and name in tool_names(req)) ->
        {:error, -32602, "Unknown tool"}

      req.strict and arguments != nil and not is_map(arguments) ->
        {:error, -32602, "params.arguments must be an object"}

      true ->
        {:ok, %{content: [%{type: "text", text: Input.text(req)}], isError: false}}
    end
  end

  defp method(req, _, "resources/list", _) do
    {:ok, %{resources: Enum.map(resources(req), &Map.put(&1, :mimeType, "text/plain"))}}
  end

  defp method(_req, _, "resources/templates/list", _), do: {:ok, %{resourceTemplates: []}}

  defp method(req, version, "resources/read", params) do
    uri = params["uri"]

    if req.strict and not Enum.any?(resources(req), &(&1.uri == uri)) do
      code = if version == @stateless, do: -32602, else: -32002
      {:error, code, "Resource not found"}
    else
      uri = if is_binary(uri), do: uri, else: hd(resources(req)).uri
      {:ok, %{contents: [%{uri: uri, mimeType: "text/plain", text: Input.text(req)}]}}
    end
  end

  defp method(req, _, "prompts/list", _) do
    prompts =
      for name <- prompt_names(req),
          do: %{name: name, description: "Leywn mock prompt #{name}", arguments: []}

    {:ok, %{prompts: prompts}}
  end

  defp method(req, _, "prompts/get", params) do
    if req.strict and params["name"] not in prompt_names(req) do
      {:error, -32602, "Unknown prompt"}
    else
      message = %{role: "user", content: %{type: "text", text: Input.text(req)}}
      {:ok, %{description: "Leywn mock prompt", messages: [message]}}
    end
  end

  defp method(req, _, "completion/complete", params) do
    with :ok <-
           Input.validate(req, params, [
             {"ref", :required, {:object, [{"type", :required, :string}]}},
             {"argument", :required,
              {:object, [{"name", :required, :string}, {"value", :required, :text}]}}
           ])
           |> invalid_params() do
      {:ok, %{completion: %{values: [Input.text(req)], total: 1, hasMore: false}}}
    end
  end

  defp method(_, _, _, _), do: {:error, -32601, "Method not found"}

  defp invalid_params(:ok), do: :ok
  defp invalid_params({:error, _, message}), do: {:error, -32602, message}

  defp tool_names(req), do: req.echo.tools || ["echo"]
  defp prompt_names(req), do: req.echo.prompts || ["greeting"]

  defp resources(req) do
    for name <- req.echo.resources || ["greeting"] do
      uri = if String.contains?(name, "://"), do: name, else: "leywn://resource/#{name}"
      %{uri: uri, name: name}
    end
  end

  # There is nothing that could ever change, so the subscription is
  # acknowledged and closed rather than held open.
  defp subscribe(id, filter) do
    meta = %{"io.modelcontextprotocol/subscriptionId" => id}
    accepted = Map.take(filter, ~w(toolsListChanged promptsListChanged resourcesListChanged))

    {:sse,
     [
       {nil,
        %{
          jsonrpc: "2.0",
          method: "notifications/subscriptions/acknowledged",
          params: %{_meta: meta, notifications: accepted}
        }},
       {nil, %{jsonrpc: "2.0", id: id, result: %{resultType: "complete", _meta: meta}}}
     ]}
  end

  # ---- HTTP+SSE (2024-11-05) -------------------------------------------------

  # The one transport here that needs state: an open stream per session. Their
  # number, lifetime and backlog are all bounded.
  def max_streams, do: Input.int_env("LEYWN_AI_MAX_SSE_STREAMS", 100)
  def stream_ttl, do: Input.int_env("LEYWN_AI_SSE_TTL_SECONDS", 300)

  defp open_stream(req) do
    accept = req.conn |> get_req_header("accept") |> Enum.join(",")

    cond do
      req.strict and not (accept =~ "text/event-stream") ->
        {:error, 406, "Accept must include text/event-stream"}

      Registry.count(Leywn.AI.Sessions) >= max_streams() ->
        {:error, 503, "Too many open MCP streams", [{"retry-after", "5"}]}

      true ->
        {:stream, &serve_stream(&1)}
    end
  end

  defp serve_stream(conn) do
    session = Input.id("")
    {:ok, _} = Registry.register(Leywn.AI.Sessions, session, nil)
    ttl = stream_ttl() * 1000

    base = String.replace(conn.request_path, ~r{(/sse)?/?$}, "")

    conn =
      conn
      |> put_resp_content_type("text/event-stream")
      |> put_resp_header("cache-control", "no-cache")
      |> put_resp_header("x-accel-buffering", "no")
      |> send_chunked(200)

    try do
      case chunk(conn, AI.sse_event({"endpoint", "#{base}/messages?sessionId=#{session}"})) do
        {:ok, conn} -> pump(conn, System.monotonic_time(:millisecond) + ttl)
        {:error, _} -> conn
      end
    after
      Registry.unregister(Leywn.AI.Sessions, session)
    end
  end

  defp pump(conn, deadline) do
    left = deadline - System.monotonic_time(:millisecond)

    if left <= 0 do
      conn
    else
      data =
        receive do
          {:mcp_message, message} -> AI.sse_event({"message", message})
        after
          min(left, 15_000) -> ": keep-alive\n\n"
        end

      case chunk(conn, data) do
        {:ok, conn} -> pump(conn, deadline)
        {:error, _} -> conn
      end
    end
  end

  defp legacy_post(req) do
    session = req.conn.query_params["sessionId"]

    case is_binary(session) && Registry.lookup(Leywn.AI.Sessions, session) do
      [{pid, _}] ->
        case messages(req, @legacy) do
          {:json, _, body} -> forward(pid, body)
          other -> other
        end

      _ ->
        if req.strict,
          do: {:error, 404, "Unknown or expired sessionId; open the stream with GET first"},
          else: messages(req, @legacy)
    end
  end

  defp forward(pid, body) do
    case Process.info(pid, :message_queue_len) do
      {:message_queue_len, n} when n < @max_queue ->
        for message <- List.wrap(body), do: send(pid, {:mcp_message, message})
        {:empty, 202}

      _ ->
        {:error, 503, "The stream is not being read"}
    end
  end
end
