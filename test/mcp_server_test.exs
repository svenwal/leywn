defmodule Leywn.MCPServerTest do
  use ExUnit.Case, async: true
  import Leywn.AIHelpers

  @accept {"accept", "application/json, text/event-stream"}
  @version "2025-11-25"

  defp rpc(method, params, headers \\ [{"mcp-protocol-version", @version}]) do
    body = %{jsonrpc: "2.0", id: 1, method: method, params: params}
    post("/mcp", body, [@accept | headers])
  end

  defp tool(name, arguments),
    do: json(rpc("tools/call", %{name: name, arguments: arguments}))["result"]

  defp text(name, arguments) do
    result = tool(name, arguments)
    refute result["isError"], inspect(result)
    hd(result["content"])["text"]
  end

  defp data(name, arguments \\ %{}), do: Jason.decode!(text(name, arguments))

  test "initialize negotiates the version and offers tools only" do
    for {asked, answered} <- [{"2025-06-18", "2025-06-18"}, {"2030-01-01", "2025-11-25"}] do
      params = %{
        protocolVersion: asked,
        capabilities: %{},
        clientInfo: %{name: "t", version: "1"}
      }

      result = json(rpc("initialize", params, []))["result"]
      assert result["protocolVersion"] == answered
      assert result["capabilities"] == %{"tools" => %{}}
    end

    assert json(rpc("resources/list", %{}))["error"]["code"] == -32601
    assert json(rpc("ping", %{}))["result"] == %{}
  end

  test "2026-07-28 is served on the same endpoint" do
    meta = %{
      "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
      "io.modelcontextprotocol/clientCapabilities" => %{}
    }

    headers = [{"mcp-protocol-version", "2026-07-28"}, {"mcp-method", "server/discover"}]
    result = json(rpc("server/discover", %{_meta: meta}, headers))["result"]
    assert result["capabilities"] == %{"tools" => %{}}
  end

  test "every listed tool has a schema" do
    tools = json(rpc("tools/list", %{}))["result"]["tools"]
    assert length(tools) == 18
    assert Enum.all?(tools, &(&1["inputSchema"]["type"] == "object"))
  end

  test "utility tools do real work" do
    assert data("generate_uuid")["uuid"] =~ ~r/^[0-9a-f-]{36}$/
    assert data("generate_uuid", %{format: "guid"})["guuid"] =~ "{"
    assert data("random_value", %{type: "int", min: 3, max: 3})["value"] == 3

    assert data("random_value", %{type: "lorem_ipsum", paragraphs: 2})["paragraphs"] |> length() ==
             2

    assert data("random_value", %{type: "email"})["email"] =~ "@"
    assert data("current_time", %{timezone: "Europe/Berlin"})["timezone"] == "Europe/Berlin"
    assert data("current_time")["timezone"] == "UTC"
    assert data("caller_ip")["ipv4"]
    assert data("server_health")["status"] == "ok"

    assert data("hash", %{algorithm: "md5", text: "a"})["hash"] ==
             "0cc175b9c0f1b6a831c399e269772661"

    assert text("encode", %{codec: "base64", text: "hi"}) == "aGk="
    assert text("decode", %{codec: "base64", text: "aGk="}) == "hi"
    assert text("decode", %{codec: "jwt", text: jwt()}) =~ "tester"
    assert text("decode", %{codec: "base64", text: "/w=="}) =~ "Base64 encoded"
    assert text("format_text", %{format: "toUpper", text: "abc"}) == "ABC"
    assert data("delay", %{milliseconds: 5})["delayed_ms"] == 5
    assert [%{"type" => "image", "data" => png}] = tool("color_image", %{rgb: "f00"})["content"]
    assert <<137, "PNG", _::binary>> = Base.decode64!(png)
    assert data("echo_request")["path"] == "/mcp"
  end

  test "mock tools read and write through the mock API" do
    assert "marketplace" in Enum.map(data("mock_list_apis")["mocks"], & &1["name"])
    assert data("mock_describe", %{mock: "marketplace"})
    users = data("mock_read", %{mock: "marketplace", collection: "users", query: %{_limit: 2}})
    assert length(users) == 2
    target = %{mock: "marketplace", collection: "orders"}
    created = data("mock_create", Map.put(target, :record, %{name: "mcp test"}))
    id = to_string(created["id"])
    changed = Map.merge(target, %{id: id, record: %{name: "changed"}})
    assert data("mock_update", changed)["name"] == "changed"
    assert data("mock_read", Map.put(target, :id, id))["name"] == "changed"
    data("mock_delete", Map.put(target, :id, id))
    assert tool("mock_read", Map.put(target, :id, id))["isError"]
  end

  test "bad arguments are failed calls, not crashes" do
    for {name, arguments} <- [
          {"hash", %{algorithm: "sha1", text: "a"}},
          {"hash", %{text: "a"}},
          {"encode", %{codec: "base64", text: 5}},
          {"decode", %{codec: "hex", text: "zz"}},
          {"encode", %{codec: "base64", text: String.duplicate("a", 70_000)}},
          {"random_value", %{type: "int", min: 5, max: 1}},
          {"current_time", %{timezone: "../../health"}},
          {"current_time", %{timezone: "Mars/Olympus"}},
          {"color_image", %{rgb: "f00", width: 5000}},
          {"delay", %{milliseconds: 30_000}},
          {"mock_describe", %{mock: ".."}},
          {"mock_read", %{mock: "marketplace", collection: "users/../.."}},
          {"mock_read", %{mock: "marketplace", collection: "users", query: %{a: %{b: 1}}}}
        ] do
      assert tool(name, arguments)["isError"],
             "#{name} #{inspect(arguments) |> String.slice(0, 80)}"
    end

    assert json(rpc("tools/call", %{name: "rm_rf"}))["error"]["code"] == -32602
  end

  test "protocol violations and wrong methods are refused" do
    assert get("/mcp").status == 405
    assert post("/mcp", "{", [@accept]).status == 400
    assert rpc("tools/list", %{}, [{"mcp-protocol-version", "1999-01-01"}]).status == 400
    assert post("/mcp", %{jsonrpc: "2.0", id: 1, method: "ping"}).status == 406
  end

  test "mock controls have no effect on the real server" do
    headers = [{"mcp-protocol-version", @version}, {"echo-status", "500"}, {"echo-tools", "x"}]
    conn = rpc("tools/list", %{}, headers)
    assert conn.status == 200
    assert length(json(conn)["result"]["tools"]) == 18
  end
end

defmodule Leywn.MCPServerSwitchTest do
  use ExUnit.Case, async: false
  import Leywn.AIHelpers

  test "a foreign browser origin is refused once LEYWN_CORS_ORIGIN is set" do
    System.put_env("LEYWN_CORS_ORIGIN", "https://ok.example")
    on_exit(fn -> System.delete_env("LEYWN_CORS_ORIGIN") end)
    body = %{jsonrpc: "2.0", id: 1, method: "ping"}
    accept = {"accept", "application/json, text/event-stream"}
    assert post("/mcp", body, [accept, {"origin", "https://evil.example"}]).status == 403
    assert post("/mcp", body, [accept, {"origin", "https://ok.example"}]).status == 200
    assert post("/mcp", body, [accept]).status == 200
  end

  test "LEYWN_MCP_SERVER=false removes the endpoint" do
    System.put_env("LEYWN_MCP_SERVER", "false")
    on_exit(fn -> System.delete_env("LEYWN_MCP_SERVER") end)
    assert post("/mcp", %{}).status == 404
  end
end
