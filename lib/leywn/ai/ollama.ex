defmodule Leywn.AI.Ollama do
  @moduledoc "The Ollama API. Unlike the others it streams NDJSON, and by default."

  alias Leywn.AI.Input

  @max_embedding_inputs 64

  def handle(req) do
    case {req.method, req.path} do
      {"POST", path} when path in [[], ["api", "chat"]] ->
        chat(req)

      {"POST", ["api", "generate"]} ->
        generate(req)

      {"POST", ["api", "embed"]} ->
        embed(req)

      {"GET", ["api", "tags"]} ->
        tags()

      {"GET", ["api", "version"]} ->
        {:json, 200, %{version: "0.0.0-leywn"}}

      {_, path}
      when path in [
             [],
             ["api", "chat"],
             ["api", "generate"],
             ["api", "embed"],
             ["api", "tags"],
             ["api", "version"]
           ] ->
        {:error, 405, "Method not allowed"}

      _ ->
        {:error, 404, "Unknown endpoint"}
    end
  end

  defp chat(req) do
    message =
      {:object,
       [
         {"role", :required, {:enum, ["system", "user", "assistant", "tool"]}},
         {"content", :optional, :text}
       ]}

    with :ok <-
           Input.validate(req, req.json, [
             {"model", :required, :string},
             {"messages", :required, {:each, message}},
             {"stream", :optional, :boolean},
             {"tools", :optional, {:each, :object}}
           ]) do
      answered_tool? = Input.get(Input.last(Input.get(req.json, "messages")), "role") == "tool"
      call = if answered_tool?, do: nil, else: req.echo.tool

      full =
        if call,
          do: %{
            role: "assistant",
            content: "",
            tool_calls: [%{function: %{name: call.name, arguments: call.args}}]
          },
          else: %{role: "assistant", content: Input.text(req)}

      reply(req, call, fn
        {:chunk, chunk} -> %{message: %{role: "assistant", content: chunk}}
        :empty -> %{message: %{role: "assistant", content: ""}}
        :full -> %{message: full}
      end)
    end
  end

  defp generate(req) do
    with :ok <-
           Input.validate(req, req.json, [
             {"model", :required, :string},
             {"prompt", :optional, :text},
             {"system", :optional, :text},
             {"stream", :optional, :boolean}
           ]) do
      reply(req, nil, fn
        {:chunk, chunk} -> %{response: chunk}
        :empty -> %{response: ""}
        :full -> %{response: Input.text(req)}
      end)
    end
  end

  defp reply(req, call, shape) do
    text = Input.text(req)
    {input, output} = Input.tokens(req, text)
    base = %{model: Input.string(req.json, "model", "leywn-mock"), created_at: Input.timestamp()}

    final = %{
      done: true,
      done_reason: "stop",
      total_duration: 1_000_000,
      load_duration: 0,
      prompt_eval_count: input,
      eval_count: output
    }

    cond do
      Input.get(req.json, "stream") == false ->
        {:json, 200, base |> Map.merge(shape.(:full)) |> Map.merge(final)}

      true ->
        pieces =
          if call,
            do: [shape.(:full)],
            else: Enum.map(Input.chunks(text), &shape.({:chunk, &1}))

        {:ndjson,
         Enum.map(pieces, &(base |> Map.merge(&1) |> Map.put(:done, false))) ++
           [base |> Map.merge(shape.(:empty)) |> Map.merge(final)]}
    end
  end

  defp embed(req) do
    with :ok <-
           Input.validate(req, req.json, [
             {"model", :required, :string},
             {"input", :required, {:custom, &input/2}}
           ]) do
      inputs = List.wrap(Input.get(req.json, "input"))

      if length(inputs) > @max_embedding_inputs do
        {:error, 400, "input: at most #{@max_embedding_inputs} entries"}
      else
        {:json, 200,
         %{
           model: Input.string(req.json, "model", "leywn-mock"),
           embeddings: Enum.map(inputs, &Leywn.AI.OpenAI.vector(&1, 768))
         }}
      end
    end
  end

  defp input(v, _) when is_binary(v), do: :ok
  defp input(v, name), do: Input.check({:nonempty, :text}, v, name)

  defp tags do
    models =
      for name <- ["llama3.2:latest", "nomic-embed-text:latest"] do
        %{name: name, model: name, modified_at: "2026-01-01T00:00:00Z", size: 0}
      end

    {:json, 200, %{models: models}}
  end
end
