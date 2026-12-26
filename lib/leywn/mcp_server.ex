defmodule Leywn.MCPServer do
  @moduledoc """
  Leywn's own features as MCP tools, served at `/mcp`. Unlike `/ai/mcp`, which
  answers with canned data, these tools really do what they say.

  Each tool is carried out as an in-process request to the HTTP endpoint that
  offers the feature, so every size limit, rate limit and read-only setting
  applies to an agent exactly as it does to any other client, and there is only
  one place where input is validated.

  `LEYWN_MCP_SERVER=false` switches the server off.
  """

  @max_delay 5_000
  @max_image_side 512
  @name ~r/\A[A-Za-z0-9_.\-]{1,128}\z/
  @codecs ~w(base64 hex url rot13)
  @formats ~w(json yaml xml camelCase kebab-case snake_case toUpper toLower collapse-lines)

  def enabled?, do: System.get_env("LEYWN_MCP_SERVER") != "false"

  @doc """
  MCP asks servers to check `Origin`. Browsers are held to the same
  `LEYWN_CORS_ORIGIN` as everywhere else; other clients send no origin.
  """
  def origin_allowed?(conn) do
    case {System.get_env("LEYWN_CORS_ORIGIN"), Plug.Conn.get_req_header(conn, "origin")} do
      {allowed, [origin | _]} when allowed not in [nil, "", "*"] -> origin == allowed
      _ -> true
    end
  end

  def instructions do
    "Leywn utility and demo tools: identifiers, random data, time, hashing, encoding, " <>
      "text formatting, request echo, and mock REST APIs with demo data."
  end

  # ---- Tool catalogue --------------------------------------------------------

  def tools do
    read = [
      tool("echo_request", "Show how this server received the current MCP HTTP request", %{}),
      tool("generate_uuid", "Generate a UUID, or a brace-wrapped GUID", %{
        format: enum(~w(uuid guid))
      }),
      tool(
        "random_value",
        "Generate random test data",
        %{
          type: enum(~w(all int uint lorem_ipsum name email color)),
          min: integer("Lower bound, for int"),
          max: integer("Upper bound, for int"),
          paragraphs: integer("Paragraphs of lorem ipsum, 1 to 32")
        },
        ["type"]
      ),
      tool("current_time", "Current date and time, in UTC or an IANA timezone", %{
        timezone: string("For example Europe/Berlin")
      }),
      tool("caller_ip", "IP address this server sees for the caller", %{}),
      tool("server_health", "Status, version and uptime of this server", %{}),
      tool(
        "hash",
        "Hash a text",
        %{algorithm: enum(~w(sha256 md5)), text: string("Text to hash")},
        ["algorithm", "text"]
      ),
      tool(
        "encode",
        "Encode a text",
        %{codec: enum(@codecs), text: string("Text to encode")},
        ["codec", "text"]
      ),
      tool(
        "decode",
        "Decode a text, or read the header and claims of a JWT",
        %{codec: enum(@codecs ++ ["jwt"]), text: string("Text to decode")},
        ["codec", "text"]
      ),
      tool(
        "format_text",
        "Pretty-print JSON, YAML or XML, or convert naming and case",
        %{format: enum(@formats), text: string("Text to transform")},
        ["format", "text"]
      ),
      tool(
        "color_image",
        "A solid-colour PNG",
        %{
          rgb: string("Hex colour such as ff8800"),
          width: integer("1 to #{@max_image_side}"),
          height: integer("1 to #{@max_image_side}")
        },
        ["rgb"]
      ),
      tool(
        "delay",
        "Wait before answering, to test timeouts",
        %{milliseconds: integer("0 to #{@max_delay}")},
        ["milliseconds"]
      ),
      tool("mock_list_apis", "List the mock REST APIs", %{}),
      tool(
        "mock_describe",
        "Collections and record counts of a mock API",
        %{mock: string("Mock name")},
        ["mock"]
      ),
      tool(
        "mock_read",
        "Read records from a mock API: a collection, one record, or its related records",
        %{
          mock: string("Mock name"),
          collection: string("Collection name"),
          id: string("Record id"),
          child: string("Related collection, together with id"),
          query: %{
            type: "object",
            description: "Field filters and _page, _limit, _sort, _order, q"
          }
        },
        ["mock", "collection"]
      )
    ]

    if Leywn.Mock.Config.readonly?(), do: read, else: read ++ write_tools()
  end

  defp write_tools do
    target = %{mock: string("Mock name"), collection: string("Collection name")}
    record = %{type: "object", description: "The record, or the fields to change"}
    with_id = Map.put(target, :id, string("Record id"))

    [
      tool(
        "mock_create",
        "Create a record in a mock API (held in memory for a limited time)",
        Map.put(target, :record, record),
        ["mock", "collection", "record"],
        false
      ),
      tool(
        "mock_update",
        "Change some fields of a record in a mock API",
        Map.put(with_id, :record, record),
        ["mock", "collection", "id", "record"],
        false
      ),
      tool(
        "mock_delete",
        "Delete a record from a mock API",
        with_id,
        ["mock", "collection", "id"],
        false
      )
    ]
  end

  defp tool(name, description, properties, required \\ [], read_only \\ true) do
    %{
      name: name,
      description: description,
      inputSchema: %{type: "object", properties: properties, required: required},
      annotations: %{readOnlyHint: read_only, openWorldHint: false}
    }
  end

  defp string(description), do: %{type: "string", description: description}
  defp integer(description), do: %{type: "integer", description: description}
  defp enum(values), do: %{type: "string", enum: values}

  # ---- Calls -----------------------------------------------------------------

  @doc "`{:ok, result}` for a tools/call, or `:unknown` if there is no such tool."
  def call(conn, name, arguments) do
    case Enum.find(tools(), &(&1.name == name)) do
      nil ->
        :unknown

      tool ->
        arguments = arguments || %{}

        case check(tool.inputSchema, arguments) do
          :ok -> {:ok, run(name, arguments, conn)}
          {:error, message} -> {:ok, failure(message)}
        end
    end
  end

  # A mistake in the arguments is reported as a failed call rather than a
  # protocol error, so that the model sees it and can correct itself.
  defp check(_schema, arguments) when not is_map(arguments),
    do: {:error, "arguments must be an object"}

  defp check(schema, arguments) do
    missing = Enum.reject(schema.required, &Map.has_key?(arguments, &1))

    wrong =
      Enum.find(schema.properties, fn {key, spec} ->
        case Map.fetch(arguments, Atom.to_string(key)) do
          {:ok, value} -> not fits?(spec, value)
          :error -> false
        end
      end)

    cond do
      missing != [] -> {:error, "missing argument: #{hd(missing)}"}
      wrong != nil -> {:error, "invalid argument: #{elem(wrong, 0)}"}
      true -> :ok
    end
  end

  defp fits?(%{enum: values}, v), do: v in values
  defp fits?(%{type: "string"}, v), do: is_binary(v)
  defp fits?(%{type: "integer"}, v), do: is_integer(v)
  defp fits?(%{type: "object"}, v), do: is_map(v)

  defp run("echo_request", _, conn) do
    conn = Plug.Conn.fetch_query_params(conn)
    body = %{present: true, included: false, reason: "mcp_message"}
    success(Jason.encode!(Leywn.Echo.build(conn, body), pretty: true))
  end

  defp run("generate_uuid", args, conn),
    do: get(conn, if(args["format"] == "guid", do: "/guuid", else: "/uuid"))

  defp run("random_value", %{"type" => type} = args, conn) do
    case type do
      "all" ->
        get(conn, "/random")

      "int" ->
        case args do
          %{"min" => min, "max" => max} -> get(conn, "/random/int/#{min}/#{max}")
          _ -> get(conn, "/random/int")
        end

      "lorem_ipsum" ->
        get(conn, "/random/lorem-ipsum/#{args["paragraphs"] || 1}")

      type ->
        get(conn, "/random/#{type}")
    end
  end

  defp run("current_time", %{"timezone" => zone}, conn) when zone != "" do
    if Regex.match?(~r{\A[A-Za-z0-9_+\-]+(/[A-Za-z0-9_+\-]+)*\z}, zone) and
         byte_size(zone) <= 64,
       do: get(conn, "/time/" <> zone),
       else: failure("invalid argument: timezone")
  end

  defp run("current_time", _, conn), do: get(conn, "/time")
  defp run("caller_ip", _, conn), do: get(conn, "/ip")
  defp run("server_health", _, conn), do: get(conn, "/health")

  defp run("hash", %{"algorithm" => algorithm, "text" => text}, conn),
    do: post_text(conn, "/hash/#{algorithm}", text)

  defp run("encode", %{"codec" => codec, "text" => text}, conn),
    do: post_text(conn, "/encode/#{codec}", text)

  defp run("decode", %{"codec" => codec, "text" => text}, conn),
    do: post_text(conn, "/decode/#{codec}", text)

  defp run("format_text", %{"format" => format, "text" => text}, conn),
    do: post_text(conn, "/format/#{format}", text)

  defp run("color_image", %{"rgb" => rgb} = args, conn) do
    width = args["width"] || 64
    height = args["height"] || 64

    if Regex.match?(~r/\A[0-9A-Fa-f]{3,8}\z/, rgb) and width in 1..@max_image_side and
         height in 1..@max_image_side do
      case request(conn, :get, "/image/color/#{rgb}/#{width}/#{height}", nil, []) do
        {200, png} ->
          %{
            content: [%{type: "image", data: Base.encode64(png), mimeType: "image/png"}],
            isError: false
          }

        {_, body} ->
          failure(body)
      end
    else
      failure("invalid argument: rgb, width or height")
    end
  end

  defp run("delay", %{"milliseconds" => ms}, conn) when ms in 0..@max_delay,
    do: get(conn, "/delay/#{ms}")

  defp run("delay", _, _), do: failure("milliseconds must be from 0 to #{@max_delay}")
  defp run("mock_list_apis", _, conn), do: get(conn, "/mocks")

  defp run("mock_describe", %{"mock" => mock}, conn),
    do: mock_path([mock], &get(conn, &1))

  defp run("mock_read", %{"mock" => mock, "collection" => collection} = args, conn) do
    segments =
      case args do
        %{"id" => id, "child" => child} -> [mock, collection, id, child]
        %{"id" => id} -> [mock, collection, id]
        _ -> [mock, collection]
      end

    query = Map.get(args, "query", %{})

    if Enum.all?(query, fn {_, v} -> is_binary(v) or is_number(v) or is_boolean(v) end) do
      suffix = if query == %{}, do: "", else: "?" <> URI.encode_query(query)
      mock_path(segments, &get(conn, &1 <> suffix))
    else
      failure("query values must be strings, numbers or booleans")
    end
  end

  defp run("mock_create", %{"mock" => m, "collection" => c, "record" => record}, conn),
    do: mock_path([m, c], &write(conn, :post, &1, record))

  defp run("mock_update", %{"mock" => m, "collection" => c, "id" => id, "record" => r}, conn),
    do: mock_path([m, c, id], &write(conn, :patch, &1, r))

  defp run("mock_delete", %{"mock" => m, "collection" => c, "id" => id}, conn),
    do: mock_path([m, c, id], &write(conn, :delete, &1, nil))

  # Names become path segments, so only plain ones are let through.
  defp mock_path(segments, fun) do
    if Enum.all?(segments, &(Regex.match?(@name, &1) and &1 not in [".", ".."])),
      do: fun.("/mocks/" <> Enum.join(segments, "/")),
      else: failure("invalid mock, collection or id")
  end

  # ---- In-process requests ---------------------------------------------------

  defp get(conn, path), do: conn |> request(:get, path, nil, []) |> result()

  defp post_text(conn, path, text),
    do: conn |> request(:post, path, text, [{"content-type", "text/plain"}]) |> result()

  defp write(conn, method, path, record) do
    body = if record, do: Jason.encode!(record)
    conn |> request(method, path, body, [{"content-type", "application/json"}]) |> result()
  end

  # The caller's address is carried over so that per-client limits still apply.
  # The task keeps the adapter's messages out of the connection's mailbox.
  defp request(outer, method, path, body, headers) do
    forwarded = for {"x-forwarded-for", v} <- outer.req_headers, do: {"x-forwarded-for", v}

    Task.async(fn ->
      conn = Plug.Adapters.Test.Conn.conn(%Plug.Conn{}, method, path, body)

      conn = %{
        conn
        | remote_ip: outer.remote_ip,
          host: outer.host,
          port: outer.port,
          scheme: outer.scheme,
          req_headers: headers ++ forwarded
      }

      response = Leywn.Router.call(conn, Leywn.Router.init([]))
      {response.status, response.resp_body}
    end)
    |> Task.await(60_000)
  end

  defp result({status, body}) do
    cond do
      status >= 400 -> failure(body)
      String.valid?(body) -> success(body)
      true -> success("Binary result, Base64 encoded: " <> Base.encode64(body))
    end
  end

  defp success(text), do: %{content: [%{type: "text", text: text}], isError: false}
  defp failure(text), do: %{content: [%{type: "text", text: text}], isError: true}
end
