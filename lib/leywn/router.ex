defmodule Leywn.Router do
  use Plug.Router
  require EEx

  # The logger runs first: Leywn.CORS halts OPTIONS preflights, so anything
  # registered after it would never see — and never log — a preflight request.
  plug(Leywn.RequestLogger)
  plug(Leywn.CloseUnreadBody)
  plug(Leywn.CORS)
  plug(:set_server_header)
  plug(:match)
  plug(:dispatch)

  # A raised exception bypasses the plugs' callbacks, so without this it became a
  # bare 500 that no log line recorded. Unlike Plug.ErrorHandler this does not
  # re-raise client errors: that kills the request process and leaves the
  # connection open.
  def call(conn, opts) do
    super(conn, opts)
  rescue
    error in Plug.Conn.WrapperError ->
      status = Plug.Exception.status(error.reason)
      conn = answer_error(error.conn, status)

      if status >= 500, do: Plug.Conn.WrapperError.reraise(error)
      conn
  end

  defp answer_error(conn, status) do
    receive do
      # Too late to answer: the response is already on its way.
      {:plug_conn, :sent} ->
        send(self(), {:plug_conn, :sent})
        conn
    after
      0 ->
        error = if status == 408, do: "request_timeout", else: "request_failed"

        conn
        |> Leywn.CloseUnreadBody.close()
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(status, Jason.encode!(%{error: error}, pretty: true))
    end
  end

  get "/" do
    if System.get_env("LEYWN_ECHO_ON_HOME") == "true" do
      conn = Plug.Conn.fetch_query_params(conn)
      max_body = Application.get_env(:leywn, :echo_max_body_bytes, 65_536)
      {body_info, conn} = Leywn.Body.read(conn, max_body)
      data = Leywn.Echo.build(conn, body_info)
      Leywn.Respond.send(conn, 200, data, root: "echo")
    else
      conn
      |> Plug.Conn.put_resp_content_type("text/html")
      |> Plug.Conn.send_resp(200, home_html(collection_url(conn), mock_links(conn)))
    end
  end

  get "/docs" do
    conn
    |> Plug.Conn.put_resp_content_type("text/html")
    |> Plug.Conn.send_resp(200, home_html(collection_url(conn), mock_links(conn)))
  end

  # Each mock renders its own Swagger UI against its own generated spec. The
  # page is the same template as the home page, pointed at a different document.
  get "/docs/mocks/:mock" do
    case Leywn.Mock.Loader.fetch(mock) do
      {:ok, loaded} ->
        conn
        |> Plug.Conn.put_resp_content_type("text/html")
        |> Plug.Conn.send_resp(
          200,
          mock_html(loaded.name, "/mocks/#{loaded.name}/openapi.json", mock_links(conn))
        )

      :error ->
        Leywn.Respond.send(conn, 404, %{error: "mock_not_found", mock: mock}, root: "error")
    end
  end

  get "/openapi.json" do
    send_spec(conn, :full)
  end

  get "/openapi-ai.json" do
    send_spec(conn, :ai)
  end

  get "/docs/ai" do
    conn
    |> Plug.Conn.put_resp_content_type("text/html")
    |> Plug.Conn.send_resp(200, ai_html(mock_links(conn)))
  end

  # ---- Mocks -----------------------------------------------------------------

  match "/mocks" do
    Leywn.Mock.Handler.handle(conn, [])
  end

  match "/mocks/*rest" do
    Leywn.Mock.Handler.handle(conn, rest)
  end

  # ---- Leywn as an MCP server ------------------------------------------------

  match "/mcp" do
    cond do
      not Leywn.MCPServer.enabled?() ->
        Leywn.Respond.send(conn, 404, %{error: "not_found"}, root: "error")

      not Leywn.MCPServer.origin_allowed?(conn) ->
        Leywn.Respond.send(conn, 403, %{error: "origin_not_allowed"}, root: "error")

      true ->
        Leywn.AI.server(conn)
    end
  end

  # ---- AI protocol mocks -----------------------------------------------------

  match "/ai/*rest" do
    Leywn.AI.handle(conn, rest)
  end

  # ---- Insomnia collection ---------------------------------------------------

  get "/request-collection" do
    collection = Leywn.InsomniaCollection.build(Leywn.Servers.base_url(conn))

    conn
    |> Plug.Conn.put_resp_header(
      "content-disposition",
      ~s(attachment; filename="leywn.insomnia.json")
    )
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(200, Jason.encode!(collection, pretty: true))
  end

  get "/request-collection/ai" do
    conn
    |> Plug.Conn.put_resp_header(
      "content-disposition",
      ~s(attachment; filename="leywn-ai.insomnia.json")
    )
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(
      200,
      Jason.encode!(Leywn.InsomniaAICollection.build(Leywn.Servers.base_url(conn)), pretty: true)
    )
  end

  # ---- Health ----------------------------------------------------------------

  get "/health" do
    started_at = Application.get_env(:leywn, :started_at, System.monotonic_time(:second))
    uptime = System.monotonic_time(:second) - started_at

    Leywn.Respond.send(
      conn,
      200,
      %{
        status: "ok",
        version: Application.spec(:leywn, :vsn) |> to_string(),
        uptime_seconds: uptime
      },
      root: "health"
    )
  end

  # ---- Echo ------------------------------------------------------------------

  match "/echo" do
    conn = Plug.Conn.fetch_query_params(conn)
    max_body = Application.get_env(:leywn, :echo_max_body_bytes, 65_536)
    {body_info, conn} = Leywn.Body.read(conn, max_body)
    data = Leywn.Echo.build(conn, body_info)
    Leywn.Respond.send(conn, 200, data, root: "echo")
  end

  match "/echo/*_" do
    conn = Plug.Conn.fetch_query_params(conn)

    max_body = Application.get_env(:leywn, :echo_max_body_bytes, 65_536)
    {body_info, conn} = Leywn.Body.read(conn, max_body)

    data = Leywn.Echo.build(conn, body_info)
    Leywn.Respond.send(conn, 200, data, root: "echo")
  end

  match "/anything" do
    conn = Plug.Conn.fetch_query_params(conn)
    max_body = Application.get_env(:leywn, :echo_max_body_bytes, 65_536)
    {body_info, conn} = Leywn.Body.read(conn, max_body)
    data = Leywn.Echo.build(conn, body_info)
    Leywn.Respond.send(conn, 200, data, root: "echo")
  end

  match "/anything/*_" do
    conn = Plug.Conn.fetch_query_params(conn)
    max_body = Application.get_env(:leywn, :echo_max_body_bytes, 65_536)
    {body_info, conn} = Leywn.Body.read(conn, max_body)
    data = Leywn.Echo.build(conn, body_info)
    Leywn.Respond.send(conn, 200, data, root: "echo")
  end

  # ---- Chaos Engineering -----------------------------------------------------

  match "/chaos-engineering" do
    conn = Plug.Conn.fetch_query_params(conn)
    max_body = Application.get_env(:leywn, :echo_max_body_bytes, 65_536)
    {body_info, conn} = Leywn.Body.read(conn, max_body)
    echo_data = Leywn.Echo.build(conn, body_info)

    case Leywn.Chaos.from_headers(conn) do
      {:ok, params} ->
        Leywn.Chaos.apply_chaos(conn, params, echo_data)

      {:error, field, msg} ->
        Leywn.Respond.send(conn, 400, %{error: "invalid_chaos_params", field: field, detail: msg},
          root: "error"
        )
    end
  end

  match "/chaos-engineering/:error_pct/:mangled_pct/:latency_pct/:max_latency" do
    conn = Plug.Conn.fetch_query_params(conn)
    max_body = Application.get_env(:leywn, :echo_max_body_bytes, 65_536)
    {body_info, conn} = Leywn.Body.read(conn, max_body)
    echo_data = Leywn.Echo.build(conn, body_info)

    case Leywn.Chaos.from_path(error_pct, mangled_pct, latency_pct, max_latency) do
      {:ok, params} ->
        Leywn.Chaos.apply_chaos(conn, params, echo_data)

      {:error, field, msg} ->
        Leywn.Respond.send(conn, 400, %{error: "invalid_chaos_params", field: field, detail: msg},
          root: "error"
        )
    end
  end

  # ---- Delay -----------------------------------------------------------------

  match "/delay/:ms" do
    case Integer.parse(ms) do
      {delay, ""} when delay >= 0 and delay <= 30_000 ->
        case Leywn.Sleepers.sleep(delay) do
          :busy ->
            busy(conn)

          _ ->
            Leywn.Respond.send(conn, 200, %{requested_ms: delay, delayed_ms: delay},
              root: "delay"
            )
        end

      {delay, ""} when delay > 30_000 ->
        Leywn.Respond.send(
          conn,
          400,
          %{error: "delay_too_large", maximum_ms: 30_000, provided_ms: delay},
          root: "error"
        )

      _ ->
        Leywn.Respond.send(conn, 400, %{error: "invalid_delay", provided: ms}, root: "error")
    end
  end

  # ---- Stream ----------------------------------------------------------------

  get "/stream/:n" do
    case Integer.parse(n) do
      {count, ""} when count >= 1 and count <= 100 ->
        conn =
          conn
          |> Plug.Conn.put_resp_content_type("application/x-ndjson")
          |> Plug.Conn.send_chunked(200)

        Enum.reduce_while(1..count, conn, fn i, conn ->
          line =
            Jason.encode!(%{
              line: i,
              total: count,
              timestamp_unix_ms: System.os_time(:millisecond)
            })

          case Plug.Conn.chunk(conn, line <> "\n") do
            {:ok, conn} -> {:cont, conn}
            {:error, _} -> {:halt, conn}
          end
        end)

      {count, ""} when count > 100 ->
        Leywn.Respond.send(conn, 400, %{error: "count_too_large", maximum: 100, provided: count},
          root: "error"
        )

      _ ->
        Leywn.Respond.send(conn, 400, %{error: "invalid_count", provided: n}, root: "error")
    end
  end

  # ---- UUID / GUID -----------------------------------------------------------

  get "/uuid" do
    Leywn.Respond.send(conn, 200, %{uuid: Leywn.Random.uuid()}, root: "uuid")
  end

  get "/guuid" do
    Leywn.Respond.send(conn, 200, %{guuid: Leywn.Random.guuid()}, root: "guuid")
  end

  # ---- Random ----------------------------------------------------------------

  get "/random" do
    data = %{
      int: Leywn.Random.random_int(),
      uint: Leywn.Random.random_uint(),
      uuid: Leywn.Random.uuid(),
      guuid: Leywn.Random.guuid(),
      lorem_ipsum: hd(Leywn.Random.lorem_ipsum(1)),
      name: Leywn.Random.random_name(),
      email: Leywn.Random.random_email(),
      color: Leywn.Random.random_color()
    }

    Leywn.Respond.send(conn, 200, data, root: "random")
  end

  get "/random/int" do
    Leywn.Respond.send(conn, 200, %{value: Leywn.Random.random_int()}, root: "random")
  end

  get "/random/int/:lower/:upper" do
    with {lo, ""} <- Integer.parse(lower),
         {hi, ""} <- Integer.parse(upper),
         true <- lo <= hi do
      Leywn.Respond.send(conn, 200, %{value: Leywn.Random.random_int(lo, hi)}, root: "random")
    else
      _ ->
        Leywn.Respond.send(conn, 400, %{error: "invalid_range", lower: lower, upper: upper},
          root: "error"
        )
    end
  end

  get "/random/uint" do
    Leywn.Respond.send(conn, 200, %{value: Leywn.Random.random_uint()}, root: "random")
  end

  get "/random/lorem-ipsum" do
    paragraphs = Leywn.Random.lorem_ipsum(1)
    Leywn.Respond.send(conn, 200, %{paragraphs: paragraphs}, root: "lorem_ipsum")
  end

  get "/random/lorem-ipsum/:count" do
    case Integer.parse(count) do
      {n, ""} when n >= 1 and n <= 32 ->
        paragraphs = Leywn.Random.lorem_ipsum(n)
        Leywn.Respond.send(conn, 200, %{paragraphs: paragraphs}, root: "lorem_ipsum")

      {n, ""} when n > 32 ->
        Leywn.Respond.send(conn, 400, %{error: "count_too_large", maximum: 32, provided: n},
          root: "error"
        )

      _ ->
        Leywn.Respond.send(conn, 400, %{error: "invalid_count", provided: count}, root: "error")
    end
  end

  get "/random/name" do
    Leywn.Respond.send(conn, 200, %{name: Leywn.Random.random_name()}, root: "random")
  end

  get "/random/email" do
    Leywn.Respond.send(conn, 200, %{email: Leywn.Random.random_email()}, root: "random")
  end

  get "/random/color" do
    Leywn.Respond.send(conn, 200, Leywn.Random.random_color(), root: "random")
  end

  # ---- Status ----------------------------------------------------------------

  match "/status/:code" do
    case Integer.parse(code) do
      {status, ""} when status in 100..599 ->
        if status in 100..199 or status in [204, 304] do
          Plug.Conn.send_resp(conn, status, "")
        else
          Leywn.Respond.send(conn, status, %{status: status}, root: "status")
        end

      _ ->
        Leywn.Respond.send(conn, 400, %{error: "invalid_status_code", provided: code},
          root: "error"
        )
    end
  end

  # ---- Auth ------------------------------------------------------------------

  match "/auth/basic-auth" do
    Leywn.Auth.handle_basic(conn, "basic", "password")
  end

  match "/auth/basic-auth/:username/:password" do
    Leywn.Auth.handle_basic(conn, username, password)
  end

  match "/auth/api-key" do
    Leywn.Auth.handle_api_key(conn, "apikey", "my-key")
  end

  match "/auth/api-key/:header_name/:key_value" do
    Leywn.Auth.handle_api_key(conn, header_name, key_value)
  end

  match "/auth/jwt" do
    Leywn.Auth.handle_jwt(conn)
  end

  match "/auth/jwt/exchange" do
    Leywn.Auth.handle_jwt_exchange(conn)
  end

  match "/auth/mtls" do
    Leywn.Auth.handle_mtls(conn)
  end

  get "/auth/mtls/get-client-cert" do
    Leywn.Respond.send(
      conn,
      200,
      %{
        cert_pem: Leywn.MTLS.client_cert_pem(),
        key_pem: Leywn.MTLS.client_key_pem()
      },
      root: "client_cert"
    )
  end

  # ---- Info ------------------------------------------------------------------

  get "/ip" do
    Leywn.Respond.send(conn, 200, Leywn.Info.ip_data(conn), root: "ip")
  end

  get "/ip/v4" do
    Leywn.Respond.send(conn, 200, Leywn.Info.ipv4_data(conn), root: "ip")
  end

  get "/ip/v6" do
    Leywn.Respond.send(conn, 200, Leywn.Info.ipv6_data(conn), root: "ip")
  end

  get "/date" do
    Leywn.Respond.send(conn, 200, Leywn.Info.date_utc(), root: "date")
  end

  get "/date/*timezone_parts" do
    tz = Enum.join(timezone_parts, "/")

    case Leywn.Info.date_tz(tz) do
      {:ok, data} ->
        Leywn.Respond.send(conn, 200, data, root: "date")

      {:error, :not_found} ->
        Leywn.Respond.send(conn, 404, %{error: "unknown_timezone", timezone: tz}, root: "error")
    end
  end

  get "/time" do
    Leywn.Respond.send(conn, 200, Leywn.Info.time_utc(), root: "time")
  end

  get "/time/*timezone_parts" do
    tz = Enum.join(timezone_parts, "/")

    case Leywn.Info.time_tz(tz) do
      {:ok, data} ->
        Leywn.Respond.send(conn, 200, data, root: "time")

      {:error, :not_found} ->
        Leywn.Respond.send(conn, 404, %{error: "unknown_timezone", timezone: tz}, root: "error")
    end
  end

  # ---- Images ----------------------------------------------------------------

  get "/image/color/:rgb" do
    handle_color_image(conn, rgb, 64, 64)
  end

  get "/image/color/:rgb/:width/:height" do
    with {w, ""} <- Integer.parse(width),
         {h, ""} <- Integer.parse(height) do
      handle_color_image(conn, rgb, w, h)
    else
      _ ->
        Leywn.Respond.send(
          conn,
          400,
          %{error: "invalid_dimensions", width: width, height: height},
          root: "error"
        )
    end
  end

  get "/image/:type" do
    case Leywn.Logos.path_for(type) do
      {:ok, :file, path, content_type} ->
        conn
        |> put_binary_content_type(content_type)
        |> Plug.Conn.send_file(200, path)

      {:ok, :inline, data, content_type} ->
        conn
        |> put_binary_content_type(content_type)
        |> Plug.Conn.send_resp(200, data)

      {:error, :unsupported, reason} ->
        Leywn.Respond.send(conn, 400, %{error: reason, type: type}, root: "error")

      {:error, :unavailable, reason} ->
        Leywn.Respond.send(conn, 404, %{error: reason, type: type}, root: "error")
    end
  end

  # ---- Format endpoints (POST only) ----------------------------------------

  post("/format/json", do: handle_format(conn, &Leywn.Format.json/1))
  post("/format/yaml", do: handle_format(conn, &Leywn.Format.yaml/1))
  post("/format/xml", do: handle_format(conn, &Leywn.Format.xml/1))
  post("/format/camelCase", do: handle_format(conn, &Leywn.Format.camel_case/1))
  post("/format/kebab-case", do: handle_format(conn, &Leywn.Format.kebab_case/1))
  post("/format/snake_case", do: handle_format(conn, &Leywn.Format.snake_case/1))
  post("/format/toUpper", do: handle_format(conn, &Leywn.Format.to_upper/1))
  post("/format/toLower", do: handle_format(conn, &Leywn.Format.to_lower/1))
  post("/format/collapse-lines", do: handle_format(conn, &Leywn.Format.collapse_lines/1))

  # ---- Codec endpoints (POST only) -----------------------------------------

  post("/encode/base64", do: handle_codec(conn, &Leywn.Codec.base64_encode/1))
  post("/decode/base64", do: handle_codec(conn, &Leywn.Codec.base64_decode/1))
  post("/encode/url", do: handle_codec(conn, &Leywn.Codec.url_encode/1))
  post("/decode/url", do: handle_codec(conn, &Leywn.Codec.url_decode/1))
  post("/encode/rot13", do: handle_codec(conn, &Leywn.Codec.rot13/1))
  post("/decode/rot13", do: handle_codec(conn, &Leywn.Codec.rot13/1))
  post("/decode/jwt", do: handle_codec(conn, &Leywn.Codec.jwt_decode/1))
  post("/encode/hex", do: handle_codec(conn, &Leywn.Codec.hex_encode/1))
  post("/decode/hex", do: handle_codec(conn, &Leywn.Codec.hex_decode/1))

  # ---- Hash endpoints (POST only) ------------------------------------------

  post("/hash/sha256", do: handle_codec(conn, &Leywn.Hash.sha256/1))
  post("/hash/md5", do: handle_codec(conn, &Leywn.Hash.md5/1))

  match _ do
    Leywn.Respond.send(conn, 404, %{error: "not_found"}, root: "error")
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp handle_color_image(conn, rgb, width, height) do
    case Leywn.Logos.color_png(rgb, width, height) do
      {:ok, png} ->
        conn
        |> put_binary_content_type("image/png")
        |> Plug.Conn.send_resp(200, png)

      {:error, reason} ->
        Leywn.Respond.send(conn, 400, %{error: reason}, root: "error")
    end
  end

  # put_resp_content_type/2 appends "; charset=utf-8", which is meaningless — and
  # wrong — on a PNG or WebP payload. Set the header verbatim instead.
  defp put_binary_content_type(conn, content_type) do
    Plug.Conn.put_resp_header(conn, "content-type", content_type)
  end

  defp handle_format(conn, fun) do
    max_body = Application.get_env(:leywn, :echo_max_body_bytes, 65_536)

    case Leywn.Body.receive_body(conn, max_body) do
      {:ok, body, conn} ->
        case fun.(body) do
          {:ok, content_type, result} ->
            conn
            |> Plug.Conn.put_resp_content_type(content_type)
            |> Plug.Conn.send_resp(200, result)

          {:error, msg} ->
            Leywn.Respond.send(conn, 422, %{error: msg}, root: "error")
        end

      {:more, _partial, conn} ->
        Leywn.Respond.send(conn, 413, %{error: "payload_too_large"}, root: "error")

      {:error, _reason} ->
        Leywn.Respond.send(conn, 400, %{error: "could_not_read_body"}, root: "error")
    end
  end

  defp handle_codec(conn, fun), do: handle_format(conn, fun)

  # nosniff matters because several endpoints hand back caller-controlled bytes
  # as text/plain (/decode/base64, /format/*): without it a browser may sniff
  # such a body as HTML and run it in the origin of this server.
  defp set_server_header(conn, _opts) do
    conn
    |> Plug.Conn.put_resp_header("server", "leywn")
    |> Plug.Conn.put_resp_header("x-content-type-options", "nosniff")
  end

  defp busy(conn) do
    conn
    |> Plug.Conn.put_resp_header("retry-after", "1")
    |> Leywn.Respond.send(
      503,
      %{error: "too_many_concurrent_delays", maximum: Leywn.Sleepers.max_concurrent()},
      root: "error"
    )
  end

  defp send_spec(conn, variant) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(200, Leywn.Spec.render(variant, Leywn.Servers.servers(conn)))
  end

  defp collection_url(conn), do: Leywn.Servers.base_url(conn) <> "/request-collection"

  # The home page and every mock page carry the same set of links, so a reader
  # can move between the main API and any mock without going back to the root.
  defp mock_links(_conn) do
    for name <- Leywn.Mock.Loader.names() do
      %{name: name, docs_url: "/docs/mocks/#{name}"}
    end
  end

  EEx.function_from_file(
    :defp,
    :home_html,
    Path.join(__DIR__, "../../priv/templates/home.html.eex"),
    [:collection_url, :mock_links]
  )

  EEx.function_from_file(
    :defp,
    :mock_html,
    Path.join(__DIR__, "../../priv/templates/mock.html.eex"),
    [:mock_name, :spec_url, :mock_links]
  )

  EEx.function_from_file(
    :defp,
    :ai_html,
    Path.join(__DIR__, "../../priv/templates/ai.html.eex"),
    [:mock_links]
  )
end
