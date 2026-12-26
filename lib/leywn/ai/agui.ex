defmodule Leywn.AI.AGUI do
  @moduledoc "The AG-UI (Agent-User Interaction) protocol: one run, answered as SSE."

  alias Leywn.AI.Input

  @roles ~w(developer system assistant user tool activity reasoning)

  def handle(%{path: []} = req) do
    if req.method == "POST", do: run(req), else: {:error, 405, "Method not allowed"}
  end

  def handle(_), do: {:error, 404, "Unknown endpoint"}

  defp run(req) do
    with :ok <-
           Input.validate(req, req.json, [
             {"threadId", :required, :string},
             {"runId", :required, :string},
             {"messages", :required, {:each, {:custom, &message/2}}},
             {"tools", :optional,
              {:each,
               {:object, [{"name", :required, :string}, {"description", :required, :text}]}}},
             {"context", :optional,
              {:each, {:object, [{"description", :required, :text}, {"value", :required, :text}]}}}
           ]) do
      thread = Input.string(req.json, "threadId", Input.id("thread-"))
      run = Input.string(req.json, "runId", Input.id("run-"))
      answered_tool? = Input.get(Input.last(Input.get(req.json, "messages")), "role") == "tool"

      body =
        case if(answered_tool?, do: nil, else: req.echo.tool) do
          nil ->
            message = Input.id("msg-")

            [%{type: "TEXT_MESSAGE_START", messageId: message, role: "assistant"}] ++
              Enum.map(
                Input.chunks(Input.text(req)),
                &%{type: "TEXT_MESSAGE_CONTENT", messageId: message, delta: &1}
              ) ++
              [%{type: "TEXT_MESSAGE_END", messageId: message}]

          call ->
            id = Input.id("call-")

            [
              %{type: "TOOL_CALL_START", toolCallId: id, toolCallName: call.name},
              %{type: "TOOL_CALL_ARGS", toolCallId: id, delta: Jason.encode!(call.args)},
              %{type: "TOOL_CALL_END", toolCallId: id}
            ]
        end

      events =
        [%{type: "RUN_STARTED", threadId: thread, runId: run}] ++
          body ++ [%{type: "RUN_FINISHED", threadId: thread, runId: run}]

      {:sse, Enum.map(events, &{nil, &1})}
    end
  end

  defp message(value, name) do
    with :ok <-
           Input.check(
             {:object, [{"id", :required, :string}, {"role", :required, {:enum, @roles}}]},
             value,
             name
           ) do
      rules =
        case value["role"] do
          "assistant" -> [{"content", :optional, :text}, {"toolCalls", :optional, :list}]
          "user" -> [{"content", :required, {:custom, &Input.content/2}}]
          "tool" -> [{"content", :required, :any}, {"toolCallId", :required, :string}]
          "activity" -> [{"activityType", :required, :string}, {"content", :required, :object}]
          _ -> [{"content", :required, :text}]
        end

      Input.check({:object, rules}, value, name)
    end
  end
end
