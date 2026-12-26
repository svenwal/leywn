defmodule Leywn.AIA2ATest do
  use ExUnit.Case, async: true
  import Leywn.AIHelpers

  @v1 [{"a2a-version", "1.0"}]

  defp rpc(method, params), do: %{jsonrpc: "2.0", id: 1, method: method, params: params}

  defp message_10,
    do: %{message: %{messageId: "m1", role: "ROLE_USER", parts: [%{text: "hi"}]}}

  defp message_03,
    do: %{
      message: %{
        kind: "message",
        messageId: "m1",
        role: "user",
        parts: [%{kind: "text", text: "hi"}]
      }
    }

  test "agent card is published" do
    card = json(get("/ai/a2a/.well-known/agent-card.json"))
    assert card["name"]
    assert Enum.map(card["supportedInterfaces"], & &1["protocolVersion"]) == ["1.0", "1.0", "0.3"]
    assert card["url"] =~ ~r{/ai/a2a$}
    assert get("/ai/a2a/.well-known/agent.json").status == 200
    assert post("/ai/a2a/.well-known/agent.json", %{}).status == 405
  end

  test "1.0 JSON-RPC send, stream, get, list, cancel" do
    headers = @v1 ++ [{"echo-response", "yo"}]
    task = json(post("/ai/a2a", rpc("SendMessage", message_10()), headers))["result"]["task"]
    assert task["status"]["state"] == "TASK_STATE_COMPLETED"
    assert [%{"parts" => [%{"text" => "yo"}]}] = task["artifacts"]

    events = sse(post("/ai/a2a", rpc("SendStreamingMessage", message_10()), @v1))

    assert Enum.map(events, &(&1["result"] |> Map.keys() |> hd())) ==
             ["task", "artifactUpdate", "statusUpdate"]

    got = json(post("/ai/a2a", rpc("GetTask", %{id: task["id"]}), @v1))
    assert got["result"]["id"] == task["id"]
    assert json(post("/ai/a2a", rpc("ListTasks", %{}), @v1))["result"]["totalSize"] == 1
    canceled = json(post("/ai/a2a", rpc("CancelTask", %{id: task["id"]}), @v1))
    assert canceled["result"]["status"]["state"] == "TASK_STATE_CANCELED"
    assert sse(post("/ai/a2a", rpc("SubscribeToTask", %{id: task["id"]}), @v1)) != []
    assert json(post("/ai/a2a", rpc("GetExtendedAgentCard", %{}), @v1))["result"]["skills"]
  end

  test "0.3 JSON-RPC needs no version header" do
    task = json(post("/ai/a2a", rpc("message/send", message_03())))["result"]
    assert task["kind"] == "task"
    assert task["status"]["state"] == "completed"

    events = sse(post("/ai/a2a", rpc("message/stream", message_03())))
    assert List.last(events)["result"]["final"]
    assert json(post("/ai/a2a", rpc("tasks/get", %{id: "task-1"})))["result"]["id"] == "task-1"
  end

  test "HTTP+JSON binding" do
    task = json(post("/ai/a2a/message:send", message_10(), @v1))["task"]
    assert task["id"]
    assert length(sse(post("/ai/a2a/message:stream", message_10(), @v1))) == 3
    assert json(get("/ai/a2a/tasks/#{task["id"]}", @v1))["id"] == task["id"]
    assert json(get("/ai/a2a/tasks", @v1))["tasks"] != []
    assert post("/ai/a2a/tasks/#{task["id"]}:cancel", %{}, @v1).status == 200
    assert sse(get("/ai/a2a/tasks/#{task["id"]}:subscribe", @v1)) != []
    assert get("/ai/a2a/extendedAgentCard", @v1).status == 200
  end

  test "errors use A2A codes" do
    error = fn body, headers -> json(post("/ai/a2a", body, headers))["error"]["code"] end

    assert error.(rpc("GetTask", %{id: "nope"}), @v1) == -32001
    assert error.(rpc("GetTask", %{}), @v1) == -32602
    assert error.(rpc("Explode", %{}), @v1) == -32601
    assert error.(rpc("SendMessage", message_10()), []) == -32009
    assert error.(rpc("message/send", message_03()), @v1) == -32009
    assert error.(rpc("SendMessage", message_03()), @v1) == -32602
    assert error.(rpc("message/send", message_10()), []) == -32602
    assert error.(rpc("CreateTaskPushNotificationConfig", %{}), @v1) == -32003
    assert error.(%{id: 1, method: "GetTask"}, @v1) == -32600
    assert error.(%{}, @v1) == -32600

    two_contents = put_in(message_10(), [:message, :parts], [%{text: "a", url: "b"}])
    assert error.(rpc("SendMessage", two_contents), @v1) == -32602

    conn = get("/ai/a2a/tasks/nope", @v1)
    assert conn.status == 404
    assert hd(json(conn)["error"]["details"])["reason"] == "TASK_NOT_FOUND"
    assert get("/ai/a2a/tasks/task-1").status == 400
    assert post("/ai/a2a/message:send", %{}, @v1).status == 400
    assert get("/ai/a2a/tasks/task-1/pushNotificationConfigs", @v1).status == 400
    assert get("/ai/a2a/nope", @v1).status == 404
    assert get("/ai/a2a").status == 405
  end
end
