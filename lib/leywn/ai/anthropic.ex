defmodule Leywn.AI.Anthropic do
  @moduledoc "The Anthropic Messages API."

  import Plug.Conn, only: [get_req_header: 2]
  alias Leywn.AI.Input

  def handle(req) do
    case {req.method, req.path} do
      {"POST", path} when path in [[], ["v1", "messages"]] ->
        with :ok <- version(req), do: messages(req)

      {"POST", ["v1", "messages", "count_tokens"]} ->
        with :ok <- version(req), do: count_tokens(req)

      {"GET", ["v1", "models"]} ->
        with :ok <- version(req), do: models()

      {_, path}
      when path in [[], ["v1", "messages"], ["v1", "messages", "count_tokens"], ["v1", "models"]] ->
        {:error, 405, "Method not allowed"}

      _ ->
        {:error, 404, "Unknown endpoint"}
    end
  end

  defp version(%{strict: false}), do: :ok

  defp version(req) do
    case get_req_header(req.conn, "anthropic-version") do
      [v | _] when v != "" -> :ok
      _ -> {:error, 400, "anthropic-version: header is required"}
    end
  end

  defp rules do
    [
      {"model", :required, :string},
      {"messages", :required, {:nonempty, {:custom, &message/2}}},
      {"system", :optional, {:custom, &Input.content/2}},
      {"tools", :optional, {:each, {:custom, &tool/2}}}
    ]
  end

  defp messages(req) do
    with :ok <-
           Input.validate(
             req,
             req.json,
             rules() ++
               [
                 {"max_tokens", :required, {:integer, 1, 10_000_000}},
                 {"stream", :optional, :boolean},
                 {"temperature", :optional, {:number, 0, 1}},
                 {"top_p", :optional, {:number, 0, 1}}
               ]
           ),
         :ok <- first_not_system(req) do
      call = if answered_tool?(req), do: nil, else: req.echo.tool
      text = Input.text(req)
      {input, output} = Input.tokens(req, if(call, do: Jason.encode!(call.args), else: text))

      block =
        if call,
          do: %{type: "tool_use", id: Input.id("toolu_"), name: call.name, input: call.args},
          else: %{type: "text", text: text}

      message = %{
        id: Input.id("msg_"),
        type: "message",
        role: "assistant",
        model: Input.string(req.json, "model", "leywn-mock"),
        content: [block],
        stop_reason: if(call, do: "tool_use", else: "end_turn"),
        stop_sequence: nil,
        usage: %{input_tokens: input, output_tokens: output}
      }

      if Input.get(req.json, "stream") == true,
        do: stream(message, block),
        else: {:json, 200, message}
    end
  end

  defp first_not_system(%{strict: true, json: %{"messages" => [%{"role" => "system"} | _]}}),
    do: Input.fail("messages[0].role", "use the top-level system field for the first instruction")

  defp first_not_system(_), do: :ok

  defp answered_tool?(req) do
    case Input.get(Input.last(Input.get(req.json, "messages")), "content") do
      blocks when is_list(blocks) -> Enum.any?(blocks, &(Input.get(&1, "type") == "tool_result"))
      _ -> false
    end
  end

  defp message(value, name) do
    Input.check(
      {:object,
       [
         {"role", :required, {:enum, ["user", "assistant", "system"]}},
         {"content", :required, {:custom, &Input.content/2}}
       ]},
      value,
      name
    )
  end

  # Client tools carry a schema; Anthropic's own tools are identified by type.
  defp tool(%{"type" => type} = value, name) when type not in [nil, "custom"],
    do: Input.check({:object, [{"name", :optional, :string}]}, value, name)

  defp tool(value, name) do
    Input.check(
      {:object, [{"name", :required, :string}, {"input_schema", :required, :object}]},
      value,
      name
    )
  end

  defp stream(message, block) do
    start = %{
      message
      | content: [],
        stop_reason: nil,
        usage: %{message.usage | output_tokens: 0}
    }

    {empty, deltas} =
      case block do
        %{type: "tool_use", input: input} ->
          {%{block | input: %{}},
           [%{type: "input_json_delta", partial_json: Jason.encode!(input)}]}

        %{text: text} ->
          {%{block | text: ""}, Enum.map(Input.chunks(text), &%{type: "text_delta", text: &1})}
      end

    events =
      [
        %{type: "message_start", message: start},
        %{type: "content_block_start", index: 0, content_block: empty}
      ] ++
        Enum.map(deltas, &%{type: "content_block_delta", index: 0, delta: &1}) ++
        [
          %{type: "content_block_stop", index: 0},
          %{
            type: "message_delta",
            delta: %{stop_reason: message.stop_reason, stop_sequence: nil},
            usage: %{output_tokens: message.usage.output_tokens}
          },
          %{type: "message_stop"}
        ]

    {:sse, Enum.map(events, &{&1.type, &1})}
  end

  defp count_tokens(req) do
    with :ok <- Input.validate(req, req.json, rules()) do
      {input, _} = Input.tokens(req, "")
      {:json, 200, %{input_tokens: input}}
    end
  end

  defp models do
    data =
      for id <- ~w(claude-opus-5 claude-sonnet-5 claude-haiku-4-5) do
        %{type: "model", id: id, display_name: id, created_at: "2026-01-01T00:00:00Z"}
      end

    {:json, 200,
     %{data: data, has_more: false, first_id: hd(data).id, last_id: List.last(data).id}}
  end
end
