defmodule Leywn.InsomniaTest do
  use ExUnit.Case, async: true
  import Leywn.AIHelpers

  defp requests(path) do
    conn = get(path)
    assert conn.status == 200
    export = json(conn)
    ids = Enum.map(export["resources"], & &1["_id"])
    assert ids == Enum.uniq(ids)
    Enum.filter(export["resources"], &(&1["_type"] == "request"))
  end

  test "every request in both collections checks its result" do
    for path <- ["/request-collection", "/request-collection/ai"],
        request <- requests(path) do
      script = request["afterResponseScript"]
      assert script =~ "insomnia.test(\"status is", request["name"]
      # More than the status, except where the outcome is random by design.
      unless request["_id"] =~ "chaos" do
        assert length(String.split(script, "insomnia.test(")) > 2, request["name"]
      end
    end
  end

  test "the AI collection holds AI and MCP server requests only" do
    for request <- requests("/request-collection/ai") do
      assert request["url"] =~ ~r{\{\{ base_url \}\}/(ai|mcp)}, request["url"]
    end

    response = get("/request-collection/ai")
    assert header(response, "content-disposition") =~ "leywn-ai.insomnia.json"
    assert post("/request-collection/ai", %{}).status == 404
  end
end
