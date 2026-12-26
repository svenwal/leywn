defmodule Leywn.InsomniaMCP do
  @moduledoc "Requests against Leywn's own MCP server, shared by both collections."

  import Leywn.Insomnia, only: [header: 2, content_type: 1, json_body: 1, req: 6]

  @version "2025-11-25"

  def requests(folder) do
    init = %{
      protocolVersion: @version,
      capabilities: %{},
      clientInfo: %{name: "insomnia", version: "1.0"}
    }

    [
      rpc(folder, "init", "MCP server: initialize", "initialize", init,
        eq: {"result.serverInfo.name", "leywn"}
      ),
      rpc(folder, "list", "MCP server: tools/list", "tools/list", %{},
        eq: {"result.tools[0].name", "echo_request"}
      ),
      call(folder, "uuid", "generate_uuid", %{}, "uuid"),
      call(folder, "hash", "hash", %{algorithm: "sha256", text: "Leywn"}, "sha256"),
      call(folder, "time", "current_time", %{timezone: "Europe/Berlin"}, "Europe/Berlin"),
      call(folder, "mocks", "mock_list_apis", %{}, "marketplace"),
      call(
        folder,
        "read",
        "mock_read",
        %{mock: "marketplace", collection: "users", query: %{_limit: 2}},
        "id"
      )
    ]
  end

  defp call(folder, id, tool, arguments, expected) do
    rpc(folder, id, "MCP server: #{tool}", "tools/call", %{name: tool, arguments: arguments},
      eq: {"result.isError", false},
      text: expected
    )
  end

  defp rpc(folder, id, name, method, params, expect) do
    checks =
      Enum.map(expect, fn
        {:eq, {path, value}} -> {:eq, path, value}
        {:text, fragment} -> {:text, fragment}
      end)

    req("req_mcps_#{id}", name, "POST", "/mcp", folder,
      headers: [
        content_type("application/json"),
        header("Accept", "application/json, text/event-stream"),
        header("MCP-Protocol-Version", @version)
      ],
      body: json_body(%{jsonrpc: "2.0", id: 1, method: method, params: params}),
      checks: checks
    )
  end
end
