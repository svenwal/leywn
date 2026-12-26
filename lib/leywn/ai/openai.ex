defmodule Leywn.AI.OpenAI do
  @moduledoc """
  The OpenAI API, and the two providers that share its shape: Azure OpenAI
  (different paths) and Mistral (a subset).
  """

  alias Leywn.AI.Input

  @max_choices 8
  @max_embedding_inputs 64
  @max_dimensions 4_096
  # Bounds the size of an embeddings response, which the two limits above
  # would otherwise let reach several megabytes.
  @max_embedding_values 65_536
  @max_images 4

  def handle(%{family: :openai} = req), do: route(req, req.path)

  def handle(%{family: :mistral} = req) do
    case req.path do
      ["v1", op] when op in ["embeddings", "models"] -> route(req, req.path)
      ["v1", "chat", "completions"] -> route(req, req.path)
      ["v1", "models", _] -> route(req, req.path)
      [] -> route(req, req.path)
      _ -> not_found()
    end
  end

  def handle(%{family: :azure} = req) do
    case req.path do
      ["openai", "deployments", deployment | op] ->
        cond do
          req.strict and req.conn.query_params["api-version"] in [nil, ""] ->
            {:error, 400, "Query parameter api-version is required"}

          op in [["chat", "completions"], ["embeddings"], ["images", "generations"]] ->
            route(with_model(req, deployment), ["v1" | op])

          true ->
            not_found()
        end

      ["openai", "v1" | op] ->
        route(req, ["v1" | op])

      [] ->
        route(req, [])

      _ ->
        not_found()
    end
  end

  # Azure names the model in the path, so the body need not.
  defp with_model(%{json: json} = req, deployment) when is_map(json),
    do: %{req | json: Map.put_new(json, "model", deployment)}

  defp with_model(req, _), do: req

  defp not_found, do: {:error, 404, "Unknown endpoint"}

  defp route(%{method: "POST"} = req, path) when path in [[], ["v1", "chat", "completions"]],
    do: chat(req)

  defp route(%{method: "POST"} = req, ["v1", "responses"]), do: responses(req)
  defp route(%{method: "POST"} = req, ["v1", "embeddings"]), do: embeddings(req)
  defp route(%{method: "POST"} = req, ["v1", "images", "generations"]), do: images(req)
  defp route(%{method: "GET"} = req, ["v1", "models"]), do: models(req)
  defp route(%{method: "GET"} = req, ["v1", "models", id]), do: {:json, 200, model(req, id)}

  defp route(_, path)
       when path in [
              [],
              ["v1", "chat", "completions"],
              ["v1", "responses"],
              ["v1", "embeddings"],
              ["v1", "images", "generations"],
              ["v1", "models"]
            ],
       do: {:error, 405, "Method not allowed"}

  defp route(_, _), do: not_found()

  # ---- Chat Completions ------------------------------------------------------

  defp chat(req) do
    with :ok <-
           Input.validate(req, req.json, [
             {"model", :required, :string},
             {"messages", :required, {:nonempty, {:custom, &message/2}}},
             {"stream", :optional, :boolean},
             {"stream_options", :optional, :object},
             {"temperature", :optional, {:number, 0, 2}},
             {"top_p", :optional, {:number, 0, 1}},
             {"n", :optional, {:integer, 1, @max_choices}},
             {"max_tokens", :optional, {:integer, 1, 10_000_000}},
             {"max_completion_tokens", :optional, {:integer, 1, 10_000_000}},
             {"tools", :optional, {:each, {:custom, &tool/2}}}
           ]) do
      json = req.json
      model = Input.string(json, "model", "leywn-mock")
      answered_tool? = Input.get(Input.last(Input.get(json, "messages")), "role") == "tool"
      call = if answered_tool?, do: nil, else: req.echo.tool
      text = Input.text(req)
      arguments = call && Jason.encode!(call.args)
      {input, output} = Input.tokens(req, arguments || text)
      usage = %{prompt_tokens: input, completion_tokens: output, total_tokens: input + output}

      base = %{id: Input.id("chatcmpl-"), created: Input.now(), model: model}
      finish = if call, do: "tool_calls", else: "stop"

      tool_call =
        call &&
          %{
            id: Input.id("call_"),
            type: "function",
            function: %{name: call.name, arguments: arguments}
          }

      if Input.get(json, "stream") == true do
        stream_usage? = Input.get(Input.get(json, "stream_options"), "include_usage") == true
        chat_stream(base, text, tool_call, finish, if(stream_usage?, do: usage))
      else
        message =
          if call,
            do: %{role: "assistant", content: nil, refusal: nil, tool_calls: [tool_call]},
            else: %{role: "assistant", content: text, refusal: nil}

        n =
          case Input.get(json, "n") do
            n when is_integer(n) -> n |> max(1) |> min(@max_choices)
            _ -> 1
          end

        choices =
          for i <- 0..(n - 1),
              do: %{index: i, message: message, logprobs: nil, finish_reason: finish}

        {:json, 200,
         Map.merge(base, %{object: "chat.completion", choices: choices, usage: usage})}
      end
    end
  end

  defp chat_stream(base, text, tool_call, finish, usage) do
    base = Map.put(base, :object, "chat.completion.chunk")

    event = fn delta, reason ->
      {nil,
       Map.put(base, :choices, [
         %{index: 0, delta: delta, logprobs: nil, finish_reason: reason}
       ])}
    end

    deltas =
      if tool_call do
        first = put_in(tool_call.function.arguments, "")

        [
          %{role: "assistant", content: nil, tool_calls: [Map.put(first, :index, 0)]},
          %{tool_calls: [%{index: 0, function: %{arguments: tool_call.function.arguments}}]}
        ]
      else
        [%{role: "assistant", content: ""} | Enum.map(Input.chunks(text), &%{content: &1})]
      end

    tail =
      if usage,
        do: [{nil, Map.merge(base, %{choices: [], usage: usage})}, {nil, "[DONE]"}],
        else: [{nil, "[DONE]"}]

    {:sse, Enum.map(deltas, &event.(&1, nil)) ++ [event.(%{}, finish)] ++ tail}
  end

  defp message(value, name) do
    roles = ~w(developer system user assistant tool function)

    with :ok <- Input.check({:object, [{"role", :required, {:enum, roles}}]}, value, name) do
      case value do
        %{"role" => "assistant"} = m ->
          case m["content"] do
            nil -> :ok
            content -> Input.content(content, "#{name}.content")
          end

        %{"role" => "tool"} = m ->
          with :ok <- Input.check({:object, [{"tool_call_id", :required, :string}]}, m, name),
               do: Input.content(m["content"], "#{name}.content")

        %{"role" => "function"} ->
          :ok

        m ->
          Input.content(m["content"], "#{name}.content")
      end
    end
  end

  defp tool(%{"type" => "function"} = value, name) do
    Input.check(
      {:object, [{"function", :required, {:object, [{"name", :required, :string}]}}]},
      value,
      name
    )
  end

  defp tool(value, name),
    do:
      Input.check({:object, [{"type", :required, {:enum, ["function", "custom"]}}]}, value, name)

  # ---- Responses -------------------------------------------------------------

  defp responses(req) do
    with :ok <-
           Input.validate(req, req.json, [
             {"model", :required, :string},
             {"input", :required, {:custom, &input/2}},
             {"instructions", :optional, :text},
             {"stream", :optional, :boolean},
             {"temperature", :optional, {:number, 0, 2}},
             {"max_output_tokens", :optional, {:integer, 1, 10_000_000}},
             {"tools", :optional, {:each, {:object, [{"type", :required, :string}]}}}
           ]) do
      answered_tool? =
        Input.get(Input.last(Input.get(req.json, "input")), "type") == "function_call_output"

      call = if answered_tool?, do: nil, else: req.echo.tool
      text = Input.text(req)
      arguments = call && Jason.encode!(call.args)
      {input, output} = Input.tokens(req, arguments || text)

      item =
        if call do
          %{
            type: "function_call",
            id: Input.id("fc_"),
            call_id: Input.id("call_"),
            name: call.name,
            arguments: arguments,
            status: "completed"
          }
        else
          %{
            type: "message",
            id: Input.id("msg_"),
            status: "completed",
            role: "assistant",
            content: [%{type: "output_text", text: text, annotations: []}]
          }
        end

      response = %{
        id: Input.id("resp_"),
        object: "response",
        created_at: Input.now(),
        status: "completed",
        model: Input.string(req.json, "model", "leywn-mock"),
        output: [item],
        error: nil,
        incomplete_details: nil,
        usage: %{input_tokens: input, output_tokens: output, total_tokens: input + output}
      }

      if Input.get(req.json, "stream") == true,
        do: responses_stream(response, item),
        else: {:json, 200, response}
    end
  end

  defp input(v, _) when is_binary(v), do: :ok
  defp input(v, name), do: Input.check({:nonempty, :object}, v, name)

  defp responses_stream(response, item) do
    pending = %{response | status: "in_progress", output: [], usage: nil}
    at = %{output_index: 0}

    body =
      case item do
        %{type: "function_call", arguments: arguments} ->
          ref = Map.put(at, :item_id, item.id)

          [
            {"response.output_item.added",
             Map.put(at, :item, %{item | arguments: "", status: "in_progress"})},
            {"response.function_call_arguments.delta", Map.put(ref, :delta, arguments)},
            {"response.function_call_arguments.done",
             Map.merge(ref, %{arguments: arguments, name: item.name})}
          ]

        %{content: [part]} ->
          ref = Map.merge(at, %{item_id: item.id, content_index: 0})

          [
            {"response.output_item.added",
             Map.put(at, :item, %{item | content: [], status: "in_progress"})},
            {"response.content_part.added", Map.put(ref, :part, %{part | text: ""})}
          ] ++
            Enum.map(Input.chunks(part.text), fn delta ->
              {"response.output_text.delta", Map.put(ref, :delta, delta)}
            end) ++
            [
              {"response.output_text.done", Map.put(ref, :text, part.text)},
              {"response.content_part.done", Map.put(ref, :part, part)}
            ]
      end

    events =
      [
        {"response.created", %{response: pending}},
        {"response.in_progress", %{response: pending}}
      ] ++
        body ++
        [
          {"response.output_item.done", Map.put(at, :item, item)},
          {"response.completed", %{response: response}}
        ]

    {:sse,
     events
     |> Enum.with_index()
     |> Enum.map(fn {{type, data}, n} ->
       {type, Map.merge(data, %{type: type, sequence_number: n})}
     end)}
  end

  # ---- Embeddings ------------------------------------------------------------

  defp embeddings(req) do
    default = if req.family == :mistral, do: 1024, else: 1536

    with :ok <-
           Input.validate(req, req.json, [
             {"model", :required, :string},
             {"input", :required, {:custom, &embedding_input/2}},
             {"dimensions", :optional, {:integer, 1, @max_dimensions}},
             {"encoding_format", :optional, {:enum, ["float", "base64"]}}
           ]) do
      inputs =
        case Input.get(req.json, "input") do
          [first | _] = list when is_binary(first) or is_list(first) -> list
          nil -> [""]
          single -> [single]
        end

      dimensions =
        case Input.get(req.json, "dimensions") do
          n when is_integer(n) -> n |> max(1) |> min(@max_dimensions)
          _ -> default
        end

      cond do
        length(inputs) > @max_embedding_inputs ->
          {:error, 400, "input: at most #{@max_embedding_inputs} entries"}

        length(inputs) * dimensions > @max_embedding_values ->
          {:error, 400, "input count times dimensions must not exceed #{@max_embedding_values}"}

        true ->
          base64? = Input.get(req.json, "encoding_format") == "base64"

          data =
            inputs
            |> Enum.with_index()
            |> Enum.map(fn {input, i} ->
              vector = vector(input, dimensions)

              vector =
                if base64?,
                  do: Base.encode64(for(x <- vector, into: <<>>, do: <<x::float-32-little>>)),
                  else: vector

              %{object: "embedding", index: i, embedding: vector}
            end)

          {tokens, _} = Input.tokens(req, "")

          {:json, 200,
           %{
             object: "list",
             data: data,
             model: Input.string(req.json, "model", "leywn-mock"),
             usage: %{prompt_tokens: tokens, total_tokens: tokens}
           }}
      end
    end
  end

  defp embedding_input(v, _) when is_binary(v) and v != "", do: :ok

  defp embedding_input([_ | _] = v, name) do
    valid? =
      Enum.all?(v, &is_binary/1) or Enum.all?(v, &is_integer/1) or
        Enum.all?(v, &(is_list(&1) and Enum.all?(&1, fn t -> is_integer(t) end)))

    if valid?, do: :ok, else: Input.fail(name, "must hold only strings or only token ids")
  end

  defp embedding_input(_, name), do: Input.fail(name, "must be a non-empty string or array")

  @doc "A unit vector that is always the same for the same input."
  def vector(input, dimensions) do
    <<a::64, b::64, c::64, _::binary>> = :crypto.hash(:sha256, Jason.encode!(input))
    state = :rand.seed_s(:exsss, {a, b, c})

    {values, _} =
      Enum.map_reduce(1..dimensions, state, fn _, state ->
        {x, state} = :rand.uniform_s(state)
        {x * 2 - 1, state}
      end)

    norm = values |> Enum.reduce(0.0, fn x, sum -> sum + x * x end) |> :math.sqrt()
    Enum.map(values, &Float.round(&1 / max(norm, 1.0e-9), 8))
  end

  # ---- Images ----------------------------------------------------------------

  # There is no image model here, so every picture is the Leywn logo.
  defp images(req) do
    with :ok <-
           Input.validate(req, req.json, [
             {"prompt", :required, :string},
             {"n", :optional, {:integer, 1, @max_images}},
             {"size", :optional, :string},
             {"response_format", :optional, {:enum, ["url", "b64_json"]}}
           ]) do
      n =
        case Input.get(req.json, "n") do
          n when is_integer(n) -> n |> max(1) |> min(@max_images)
          _ -> 1
        end

      image =
        if Input.get(req.json, "response_format") == "url" do
          %{url: Leywn.Servers.base_url(req.conn) <> "/image/png"}
        else
          path = Application.app_dir(:leywn, "priv/images/leywn.png")
          %{b64_json: path |> File.read!() |> Base.encode64()}
        end

      {:json, 200, %{created: Input.now(), data: List.duplicate(image, n)}}
    end
  end

  # ---- Models ----------------------------------------------------------------

  defp models(req) do
    ids =
      if req.family == :mistral,
        do: ~w(mistral-large-latest mistral-small-latest mistral-embed),
        else: ~w(gpt-4o gpt-4o-mini text-embedding-3-small gpt-image-1)

    {:json, 200, %{object: "list", data: Enum.map(ids, &model(req, &1))}}
  end

  defp model(req, id),
    do: %{id: id, object: "model", created: 1_700_000_000, owned_by: "leywn-#{req.family}"}
end
