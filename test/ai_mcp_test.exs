defmodule Leywn.AIMCPTest do
  use ExUnit.Case, async: true
  import Leywn.AIHelpers

  @accept {"accept", "application/json, text/event-stream"}
  @current "2026-07-28"

  defp rpc(method, params \\ nil, id \\ 1) do
    message = %{jsonrpc: "2.0", id: id, method: method}
    if params, do: Map.put(message, :params, params), else: message
  end

  defp old(version, method, params \\ nil, headers \\ []) do
    headers = [@accept, {"mcp-protocol-version", version}] ++ headers
    post("/ai/mcp/#{version}", rpc(method, params), headers)
  end

  defp new(method, params \\ %{}, headers \\ []) do
    meta = %{
      "io.modelcontextprotocol/protocolVersion" => @current,
      "io.modelcontextprotocol/clientCapabilities" => %{}
    }

    standard = [@accept, {"mcp-protocol-version", @current}, {"mcp-method", method}]
    params = Map.put(params, "_meta", meta)
    post("/ai/mcp/#{@current}", rpc(method, params), standard ++ headers)
  end

  test "initialize, tools, resources and prompts on every streamable version" do
    for version <- ~w(2025-03-26 2025-06-18 2025-11-25) do
      init = %{
        protocolVersion: version,
        capabilities: %{},
        clientInfo: %{name: "t", version: "1"}
      }

      result = json(old(version, "initialize", init))["result"]
      assert result["protocolVersion"] == version
      assert result["serverInfo"]["name"] == "leywn"

      assert [%{"name" => "echo"}] = json(old(version, "tools/list"))["result"]["tools"]
      assert json(old(version, "ping"))["result"] == %{}
    end
  end

  test "echo headers shape the answers" do
    v = "2025-11-25"
    headers = [{"echo-tools", "a, b"}, {"echo-resources", "r1"}, {"echo-prompts", "p1"}]
    tools = json(old(v, "tools/list", nil, headers))["result"]["tools"]
    assert Enum.map(tools, & &1["name"]) == ["a", "b"]

    call = old(v, "tools/call", %{name: "b"}, headers ++ [{"echo-response", "done"}])
    assert json(call)["result"]["content"] == [%{"type" => "text", "text" => "done"}]

    assert [%{"uri" => uri}] = json(old(v, "resources/list", nil, headers))["result"]["resources"]
    read = json(old(v, "resources/read", %{uri: uri}, headers))
    assert hd(read["result"]["contents"])["uri"] == uri

    assert [%{"name" => "p1"}] = json(old(v, "prompts/list", nil, headers))["result"]["prompts"]
    assert json(old(v, "prompts/get", %{name: "p1"}, headers))["result"]["messages"] != []
    assert json(old(v, "resources/templates/list"))["result"]["resourceTemplates"] == []

    complete = %{ref: %{type: "ref/prompt", name: "p1"}, argument: %{name: "a", value: ""}}
    assert json(old(v, "completion/complete", complete))["result"]["completion"]["values"] != []
  end

  test "protocol errors on streamable versions" do
    v = "2025-11-25"
    assert json(old(v, "nope"))["error"]["code"] == -32601
    assert json(old(v, "tools/call", %{name: "ghost"}))["error"]["code"] == -32602
    assert json(old(v, "resources/read", %{uri: "x://y"}))["error"]["code"] == -32002
    assert json(old(v, "initialize", %{}))["error"]["code"] == -32602

    assert json(post("/ai/mcp/#{v}", %{id: 1, method: "ping"}, [@accept]))["error"]["code"] ==
             -32600

    assert post("/ai/mcp/#{v}", rpc("tools/list"), [{"mcp-protocol-version", v}]).status == 406
    assert post("/ai/mcp/#{v}", rpc("tools/list"), [@accept]).status == 400
    assert json(post("/ai/mcp/#{v}", "{", [@accept]))["error"]["code"] == -32700
    assert get("/ai/mcp/#{v}").status == 405
    assert call(:delete, "/ai/mcp/#{v}").status == 405
    assert get("/ai/mcp/1999-01-01").status == 404
    assert json(get("/ai/mcp"))["versions"] != []
  end

  test "notifications are accepted, and batches only where the revision has them" do
    note = %{jsonrpc: "2.0", method: "notifications/initialized"}
    headers = [@accept, {"mcp-protocol-version", "2025-11-25"}]
    assert post("/ai/mcp/2025-11-25", note, headers).status == 202

    batch = [rpc("ping", nil, 1), note, rpc("tools/list", nil, 2)]
    answers = json(post("/ai/mcp/2025-03-26", batch, [@accept]))
    assert Enum.map(answers, & &1["id"]) == [1, 2]
    assert post("/ai/mcp/2025-06-18", batch, [@accept]).status == 400
    assert post("/ai/mcp/2025-03-26", [], [@accept]).status == 400
    too_many = List.duplicate(rpc("ping"), 21)
    assert post("/ai/mcp/2025-03-26", too_many, [@accept]).status == 400
  end

  test "2026-07-28 discovery, results and subscriptions" do
    result = json(new("server/discover"))["result"]
    assert result["supportedVersions"] == [@current]
    assert result["resultType"] == "complete"
    assert result["ttlMs"] == 0
    assert result["cacheScope"] == "private"
    assert result["_meta"]["io.modelcontextprotocol/serverInfo"]["name"] == "leywn"

    assert json(new("tools/list"))["result"]["tools"] != []
    call = new("tools/call", %{"name" => "echo"}, [{"mcp-name", "echo"}])
    assert json(call)["result"]["resultType"] == "complete"
    encoded = {"mcp-name", "=?base64?#{Base.encode64("echo")}?="}
    assert new("tools/call", %{"name" => "echo"}, [encoded]).status == 200

    [ack, done] = sse(new("subscriptions/listen", %{"notifications" => %{}}))
    assert ack["method"] == "notifications/subscriptions/acknowledged"
    assert done["id"] == 1
  end

  test "2026-07-28 rejects non-compliant requests" do
    conn = new("ping")
    assert conn.status == 404
    assert json(conn)["error"]["code"] == -32601
    assert new("initialize").status == 404

    assert json(post("/ai/mcp/#{@current}", rpc("tools/list"), [@accept]))["error"]["code"] ==
             -32602

    conn = new("tools/call", %{"name" => "echo"})
    assert conn.status == 400
    assert json(conn)["error"]["code"] == -32020

    conn = new("tools/list", %{}, [{"mcp-method", "prompts/list"}])
    assert json(conn)["error"]["code"] == -32020

    meta = %{
      "io.modelcontextprotocol/protocolVersion" => "2030-01-01",
      "io.modelcontextprotocol/clientCapabilities" => %{}
    }

    headers = [@accept, {"mcp-protocol-version", "2030-01-01"}]
    conn = post("/ai/mcp/#{@current}", rpc("tools/list", %{_meta: meta}), headers)
    assert json(conn)["error"]["code"] == -32022
    assert json(conn)["error"]["data"]["supported"] == [@current]
  end

  # ---- 2024-11-05 HTTP+SSE, over a real socket --------------------------------

  defp open_stream do
    port = Application.get_env(:leywn, :port)
    {:ok, socket} = :gen_tcp.connect(~c"localhost", port, [:binary, active: false])

    :ok =
      :gen_tcp.send(
        socket,
        "GET /ai/mcp/2024-11-05 HTTP/1.1\r\nhost: localhost\r\naccept: text/event-stream\r\n\r\n"
      )

    socket
  end

  defp read_until(socket, pattern, seen \\ "") do
    case Regex.run(pattern, seen) do
      nil ->
        {:ok, data} = :gen_tcp.recv(socket, 0, 5_000)
        read_until(socket, pattern, seen <> data)

      match ->
        match
    end
  end

  test "2024-11-05 answers arrive on the stream" do
    socket = open_stream()

    [_, endpoint] =
      read_until(socket, ~r/event: endpoint\ndata: (\S+sessionId=\w+)\n/)

    assert post(endpoint, rpc("tools/list", nil, 7)).status == 202
    [_, data] = read_until(socket, ~r/event: message\ndata: (.+)\n/)
    assert %{"id" => 7, "result" => %{"tools" => [_]}} = Jason.decode!(data)
    :gen_tcp.close(socket)
  end

  test "2024-11-05 rejects unknown sessions and wrong methods" do
    path = "/ai/mcp/2024-11-05"
    assert post(path <> "/messages?sessionId=nope", rpc("ping")).status == 404
    assert post(path <> "/messages", rpc("ping")).status == 404
    assert post(path, rpc("ping")).status == 405
    assert get(path).status == 406
  end
end
