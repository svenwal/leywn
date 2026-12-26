defmodule Leywn.AI.Gemini do
  @moduledoc "The Google Gemini API (`generativelanguage`)."

  alias Leywn.AI.Input

  @default_model "gemini-2.5-flash"
  @operations ~w(generateContent streamGenerateContent countTokens embedContent batchEmbedContents)
  @max_embedding_inputs 64

  def handle(%{path: []} = req) do
    if req.method == "POST",
      do: generate(req, @default_model, false),
      else: {:error, 405, "Method not allowed"}
  end

  def handle(%{path: [version, "models"]} = req) when version in ["v1", "v1beta"] do
    if req.method == "GET", do: models(), else: {:error, 405, "Method not allowed"}
  end

  def handle(%{path: [version, "models", target]} = req) when version in ["v1", "v1beta"] do
    case {req.method, String.split(target, ":")} do
      {"POST", [model, "generateContent"]} -> generate(req, model, false)
      {"POST", [model, "streamGenerateContent"]} -> generate(req, model, true)
      {"POST", [_, "countTokens"]} -> count_tokens(req)
      {"POST", [_, "embedContent"]} -> embed(req)
      {"POST", [_, "batchEmbedContents"]} -> batch_embed(req)
      {"GET", [model]} -> {:json, 200, model(model)}
      {_, [_, op]} when op in @operations -> {:error, 405, "Method not allowed"}
      _ -> {:error, 404, "Unknown endpoint"}
    end
  end

  def handle(_), do: {:error, 404, "Unknown endpoint"}

  defp content_rules do
    part = {:custom, &part/2}

    {:object,
     [
       {"role", :optional, {:enum, ["user", "model", "function"]}},
       {"parts", :required, {:nonempty, part}}
     ]}
  end

  defp part(value, name) when is_map(value) and map_size(value) > 0 do
    Input.check({:object, [{"text", :optional, :text}]}, value, name)
  end

  defp part(_, name), do: Input.fail(name, "must be a non-empty object")

  defp generate(req, model, stream?) do
    with :ok <-
           Input.validate(req, req.json, [
             {"contents", :required, {:nonempty, content_rules()}},
             {"generationConfig", :optional, :object},
             {"tools", :optional, {:each, :object}}
           ]) do
      parts = Input.get(Input.last(Input.get(req.json, "contents")), "parts")

      answered_tool? =
        is_list(parts) and Enum.any?(parts, &(Input.get(&1, "functionResponse") != nil))

      call = if answered_tool?, do: nil, else: req.echo.tool
      text = Input.text(req)
      {input, output} = Input.tokens(req, if(call, do: Jason.encode!(call.args), else: text))
      response_id = Input.id("")

      response = fn parts, finish ->
        candidate = %{content: %{parts: parts, role: "model"}, index: 0}
        candidate = if finish, do: Map.put(candidate, :finishReason, "STOP"), else: candidate

        %{
          candidates: [candidate],
          usageMetadata: %{
            promptTokenCount: input,
            candidatesTokenCount: output,
            totalTokenCount: input + output
          },
          modelVersion: model,
          responseId: response_id
        }
      end

      full =
        if call, do: [%{functionCall: %{name: call.name, args: call.args}}], else: [%{text: text}]

      if stream? do
        responses =
          if call do
            [response.(full, true)]
          else
            chunks = Input.chunks(text)
            count = length(chunks)

            chunks
            |> Enum.with_index(1)
            |> Enum.map(fn {chunk, i} -> response.([%{text: chunk}], i == count) end)
          end

        # Without alt=sse the real API returns the chunks as one JSON array.
        if req.conn.query_params["alt"] == "sse",
          do: {:sse, Enum.map(responses, &{nil, &1})},
          else: {:json, 200, responses}
      else
        {:json, 200, response.(full, true)}
      end
    end
  end

  defp count_tokens(req) do
    with :ok <-
           Input.validate(req, req.json, [
             {"contents", :optional, {:nonempty, content_rules()}},
             {"generateContentRequest", :optional, :object}
           ]) do
      {input, _} = Input.tokens(req, "")
      {:json, 200, %{totalTokens: input}}
    end
  end

  defp embed(req) do
    with :ok <- Input.validate(req, req.json, [{"content", :required, content_rules()}]) do
      values = Leywn.AI.OpenAI.vector(Input.get(req.json, "content"), 768)
      {:json, 200, %{embedding: %{values: values}}}
    end
  end

  # What Google's SDKs call even for a single text.
  defp batch_embed(req) do
    entry = {:object, [{"content", :required, content_rules()}]}

    with :ok <- Input.validate(req, req.json, [{"requests", :required, {:nonempty, entry}}]) do
      requests =
        case Input.get(req.json, "requests") do
          list when is_list(list) -> list
          _ -> [nil]
        end

      if length(requests) > @max_embedding_inputs do
        {:error, 400, "requests: at most #{@max_embedding_inputs} entries"}
      else
        embeddings =
          Enum.map(
            requests,
            &%{values: Leywn.AI.OpenAI.vector(Input.get(&1, "content"), 768)}
          )

        {:json, 200, %{embeddings: embeddings}}
      end
    end
  end

  defp models do
    {:json, 200, %{models: Enum.map([@default_model, "gemini-2.5-pro"], &model/1)}}
  end

  defp model(id) do
    %{
      name: "models/" <> id,
      displayName: id,
      supportedGenerationMethods: ["generateContent", "streamGenerateContent", "countTokens"]
    }
  end
end
