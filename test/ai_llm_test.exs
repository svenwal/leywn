defmodule Leywn.AILLMTest do
  use ExUnit.Case, async: true
  import Leywn.AIHelpers

  @greeting "Hello, I am an artificial intelligence"
  @openai "/ai/llm/openai"
  @anthropic "/ai/llm/anthropic"
  @version [{"anthropic-version", "2023-06-01"}]
  @contents %{contents: [%{role: "user", parts: [%{text: "hi"}]}]}

  defp claude(extra \\ %{}), do: chat(Map.merge(%{max_tokens: 100}, extra))

  # ---- OpenAI ----------------------------------------------------------------

  test "chat completion answers with the greeting, on both paths" do
    for path <- [@openai, @openai <> "/v1/chat/completions"] do
      conn = post(path, chat())
      assert conn.status == 200
      body = json(conn)
      assert body["object"] == "chat.completion"

      assert [%{"message" => %{"content" => @greeting}, "finish_reason" => "stop"}] =
               body["choices"]

      assert body["usage"]["total_tokens"] > 0
      assert conn.resp_body =~ "\n  "
    end
  end

  test "echo-response, percent-decoded, and echo-usage are used" do
    body =
      json(
        post(@openai, chat(), [{"echo-response", "line1%0Aline2 100%"}, {"echo-usage", "7,9"}])
      )

    assert hd(body["choices"])["message"]["content"] =~ "line1"

    assert body["usage"] == %{
             "prompt_tokens" => 7,
             "completion_tokens" => 9,
             "total_tokens" => 16
           }
  end

  test "streaming ends with [DONE] and reassembles to the text" do
    body = chat(%{stream: true, stream_options: %{include_usage: true}})
    conn = post(@openai, body, [{"echo-response", "one two three"}])
    assert header(conn, "content-type") =~ "text/event-stream"
    events = sse(conn)
    assert List.last(events) == "[DONE]"
    chunks = Enum.reject(events, &(&1 == "[DONE]"))

    assert Enum.map_join(
             chunks,
             &(get_in(&1, ["choices", Access.at(0), "delta", "content"]) || "")
           ) ==
             "one two three"

    assert List.last(chunks)["usage"]["total_tokens"] > 0
  end

  test "tool call is simulated, then answered once the result comes back" do
    headers = [{"echo-tool-call", "get_weather"}, {"echo-tool-arguments", ~s({"city":"Bonn"})}]
    body = json(post(@openai, chat(), headers))
    assert [%{"finish_reason" => "tool_calls", "message" => message}] = body["choices"]

    assert [%{"function" => %{"name" => "get_weather", "arguments" => args}}] =
             message["tool_calls"]

    assert Jason.decode!(args) == %{"city" => "Bonn"}

    followup = chat(%{messages: [%{role: "tool", tool_call_id: "c1", content: "sunny"}]})
    assert hd(json(post(@openai, followup, headers))["choices"])["finish_reason"] == "stop"

    streamed = sse(post(@openai, chat(%{stream: true}), headers))
    assert Enum.any?(streamed, &(is_map(&1) and hd(&1["choices"])["delta"]["tool_calls"]))
  end

  test "non-compliant chat requests are rejected" do
    for body <- [
          %{messages: [%{role: "user", content: "x"}]},
          %{model: "m"},
          %{model: "m", messages: []},
          chat(%{messages: [%{role: "robot", content: "x"}]}),
          chat(%{messages: [%{role: "user"}]}),
          chat(%{messages: [%{role: "tool", content: "x"}]}),
          chat(%{temperature: 3}),
          chat(%{stream: "yes"}),
          chat(%{n: 1000})
        ] do
      conn = post(@openai, body)
      assert conn.status == 400, inspect(body)
      assert json(conn)["error"]["type"] == "invalid_request_error"
    end

    assert post(@openai, "not json").status == 400
    assert post(@openai, "[1]").status == 400
    assert call(:post, @openai, "{}", [{"content-type", "text/plain"}]).status == 415
    assert get(@openai <> "/v1/chat/completions").status == 405
    assert post(@openai <> "/v1/nothing", chat()).status == 404
  end

  test "input limits are enforced" do
    assert post(@openai, String.duplicate("a", 300_000)).status == 413

    deep = String.duplicate("[", 100) <> String.duplicate("]", 100)
    assert post(@openai, deep).status == 422

    for {name, value} <- [
          {"echo-response", String.duplicate("a", 4097)},
          {"echo-latency", "30001"},
          {"echo-latency", "500-100"},
          {"echo-latency", "abc"},
          {"echo-status", "200"},
          {"echo-usage", "1"},
          {"echo-tool-call", "bad name!"},
          {"echo-tools", Enum.join(1..51, ",")}
        ] do
      assert post(@openai, chat(), [{name, value}]).status == 400, name
    end
  end

  test "latency is applied" do
    started = System.monotonic_time(:millisecond)
    assert post(@openai, chat(), [{"echo-latency", "60-80"}]).status == 200
    assert System.monotonic_time(:millisecond) - started >= 60
  end

  test "echo-status forces an error in the provider's format" do
    conn = post(@openai, chat(), [{"echo-status", "429"}])
    assert conn.status == 429
    assert header(conn, "retry-after") == "1"
    assert json(conn)["error"]["type"] == "rate_limit_error"

    conn = post(@anthropic, claude(), @version ++ [{"echo-status", "529"}])
    assert conn.status == 529
    assert json(conn)["error"]["type"] == "overloaded_error"
  end

  test "responses API, plain, streamed, tool call and invalid" do
    path = @openai <> "/v1/responses"
    body = json(post(path, %{model: "m", input: "hi"}))
    assert hd(hd(body["output"])["content"])["text"] == @greeting

    events = sse(post(path, %{model: "m", input: "hi", stream: true}))
    assert hd(events)["type"] == "response.created"
    assert List.last(events)["type"] == "response.completed"
    assert Enum.map(events, & &1["sequence_number"]) == Enum.to_list(0..(length(events) - 1))

    tool = json(post(path, %{model: "m", input: "hi"}, [{"echo-tool-call", "f"}]))
    assert hd(tool["output"])["type"] == "function_call"

    assert post(path, %{model: "m"}).status == 400
    assert post(path, %{model: "m", input: []}).status == 400
  end

  test "embeddings are deterministic and bounded" do
    path = @openai <> "/v1/embeddings"
    body = %{model: "m", input: ["a", "b", "a"], dimensions: 8}
    [a, b, c] = json(post(path, body))["data"]
    assert length(a["embedding"]) == 8
    assert a["embedding"] == c["embedding"]
    refute a["embedding"] == b["embedding"]

    encoded =
      json(post(path, %{model: "m", input: "a", dimensions: 4, encoding_format: "base64"}))

    assert byte_size(Base.decode64!(hd(encoded["data"])["embedding"])) == 16

    assert post(path, %{model: "m", input: List.duplicate("a", 65)}).status == 400
    assert post(path, %{model: "m", input: "a", dimensions: 5000}).status == 400
    big = %{model: "m", input: List.duplicate("a", 40), dimensions: 4096}
    assert post(path, big).status == 400
    assert post(path, %{model: "m", input: []}).status == 400
  end

  test "image generation returns the logo" do
    path = @openai <> "/v1/images/generations"
    [image] = json(post(path, %{prompt: "a cat"}))["data"]
    assert <<137, "PNG", _::binary>> = Base.decode64!(image["b64_json"])

    urls = json(post(path, %{prompt: "a", n: 2, response_format: "url"}))["data"]
    assert length(urls) == 2
    assert hd(urls)["url"] =~ "/image/png"

    assert post(path, %{}).status == 400
    assert post(path, %{prompt: "a", n: 5}).status == 400
  end

  test "models can be listed and read" do
    assert [%{"object" => "model"} | _] = json(get(@openai <> "/v1/models"))["data"]
    assert json(get(@openai <> "/v1/models/gpt-4o"))["id"] == "gpt-4o"
    assert post(@openai <> "/v1/models", %{}).status == 405
  end

  # ---- Azure and Mistral -----------------------------------------------------

  test "Azure takes the model from the deployment and wants api-version" do
    path = "/ai/llm/azure/openai/deployments/my-gpt/chat/completions"
    body = %{messages: [%{role: "user", content: "x"}]}
    assert json(post(path <> "?api-version=2024-10-21", body))["model"] == "my-gpt"
    assert post(path, body).status == 400
    assert post("/ai/llm/azure/openai/v1/chat/completions", chat()).status == 200
    assert post("/ai/llm/azure/nope", chat()).status == 404
  end

  test "Mistral chat, embeddings and its error format" do
    assert post("/ai/llm/mistral/v1/chat/completions", chat()).status == 200
    body = json(post("/ai/llm/mistral/v1/embeddings", %{model: "m", input: "a"}))
    assert length(hd(body["data"])["embedding"]) == 1024
    assert json(post("/ai/llm/mistral", %{}))["object"] == "error"
    assert post("/ai/llm/mistral/v1/responses", %{}).status == 404
  end

  # ---- Anthropic -------------------------------------------------------------

  test "Anthropic message, streamed message and tool use" do
    body = json(post(@anthropic <> "/v1/messages", claude(), @version))
    assert body["content"] == [%{"type" => "text", "text" => @greeting}]
    assert body["stop_reason"] == "end_turn"

    events = sse(post(@anthropic, claude(%{stream: true}), @version))
    types = Enum.map(events, & &1["type"])
    assert hd(types) == "message_start"
    assert List.last(types) == "message_stop"
    assert Enum.map_join(events, &(get_in(&1, ["delta", "text"]) || "")) == @greeting

    tool = json(post(@anthropic, claude(), @version ++ [{"echo-tool-call", "f"}]))
    assert [%{"type" => "tool_use", "name" => "f", "input" => %{}}] = tool["content"]
    assert tool["stop_reason"] == "tool_use"

    streamed =
      sse(post(@anthropic, claude(%{stream: true}), @version ++ [{"echo-tool-call", "f"}]))

    assert Enum.any?(streamed, &(get_in(&1, ["delta", "type"]) == "input_json_delta"))
  end

  test "Anthropic rejects non-compliant requests" do
    assert post(@anthropic, claude()).status == 400

    for body <- [
          chat(),
          claude(%{messages: [%{role: "system", content: "x"}]}),
          claude(%{temperature: 2}),
          claude(%{tools: [%{name: "f"}]})
        ] do
      conn = post(@anthropic, body, @version)
      assert conn.status == 400, inspect(body)
      assert json(conn)["type"] == "error"
    end
  end

  test "Anthropic count_tokens and models" do
    path = @anthropic <> "/v1/messages/count_tokens"
    assert json(post(path, chat(), @version))["input_tokens"] > 0
    assert post(path, %{}, @version).status == 400
    assert json(get(@anthropic <> "/v1/models", @version))["data"] != []
    assert get(@anthropic <> "/v1/models").status == 400
  end

  # ---- Gemini ----------------------------------------------------------------

  test "Gemini generate, stream, count, embed and models" do
    base = "/ai/llm/gemini/v1beta/models"
    body = json(post(base <> "/gemini-2.5-flash:generateContent", @contents))

    assert get_in(body, ["candidates", Access.at(0), "content", "parts"]) == [
             %{"text" => @greeting}
           ]

    assert is_list(json(post(base <> "/m:streamGenerateContent", @contents)))
    events = sse(post(base <> "/m:streamGenerateContent?alt=sse", @contents))
    assert hd(List.last(events)["candidates"])["finishReason"] == "STOP"

    tool = json(post("/ai/llm/gemini", @contents, [{"echo-tool-call", "f"}]))
    assert [%{"functionCall" => %{"name" => "f"}}] = hd(tool["candidates"])["content"]["parts"]

    assert json(post(base <> "/m:countTokens", @contents))["totalTokens"] > 0
    content = %{content: %{parts: [%{text: "a"}]}}
    assert length(json(post(base <> "/m:embedContent", content))["embedding"]["values"]) == 768
    batch = %{requests: [content, content]}
    assert length(json(post(base <> "/m:batchEmbedContents", batch))["embeddings"]) == 2
    assert post(base <> "/m:batchEmbedContents", %{}).status == 400
    too_many = %{requests: List.duplicate(content, 65)}
    assert post(base <> "/m:batchEmbedContents", too_many).status == 400
    assert json(get(base))["models"] != []
    assert json(get(base <> "/gemini-2.5-pro"))["name"] == "models/gemini-2.5-pro"
  end

  test "Gemini rejects non-compliant requests" do
    path = "/ai/llm/gemini/v1beta/models/m:generateContent"

    for body <- [%{}, %{contents: []}, %{contents: [%{parts: []}]}, %{contents: [%{role: "x"}]}] do
      conn = post(path, body)
      assert conn.status == 400, inspect(body)
      assert json(conn)["error"]["status"] == "INVALID_ARGUMENT"
    end

    assert post("/ai/llm/gemini/v1beta/models/m:explode", @contents).status == 404
  end

  # ---- Ollama ----------------------------------------------------------------

  test "Ollama streams NDJSON by default and can be asked not to" do
    conn = post("/ai/llm/ollama/api/chat", chat())
    assert header(conn, "content-type") =~ "application/x-ndjson"
    lines = conn.resp_body |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)
    assert List.last(lines)["done"]
    assert Enum.map_join(lines, & &1["message"]["content"]) == @greeting

    body = json(post("/ai/llm/ollama/api/chat", chat(%{stream: false})))
    assert body["message"]["content"] == @greeting

    generated = %{model: "m", prompt: "hi", stream: false}
    assert json(post("/ai/llm/ollama/api/generate", generated))["response"] == @greeting
    embed = json(post("/ai/llm/ollama/api/embed", %{model: "m", input: ["a", "b"]}))
    assert length(embed["embeddings"]) == 2
    assert json(get("/ai/llm/ollama/api/tags"))["models"] != []
    assert json(get("/ai/llm/ollama/api/version"))["version"]
  end

  test "Ollama rejects non-compliant requests" do
    assert post("/ai/llm/ollama/api/chat", %{}).status == 400
    assert post("/ai/llm/ollama/api/generate", %{prompt: "x"}).status == 400
    assert post("/ai/llm/ollama/api/embed", %{model: "m"}).status == 400
    assert get("/ai/llm/ollama/api/chat").status == 405
    assert get("/ai/llm/ollama/api/nope").status == 404
  end

  test "unknown providers are a 404" do
    assert post("/ai/llm/skynet", chat()).status == 404
    assert post("/ai/resource", chat()).status == 404
  end

  # ---- AG-UI -----------------------------------------------------------------

  defp run_input,
    do: %{threadId: "t1", runId: "r1", messages: [%{id: "1", role: "user", content: "hi"}]}

  test "AG-UI streams a run" do
    events = sse(post("/ai/agui", run_input()))
    assert %{"type" => "RUN_STARTED", "threadId" => "t1", "runId" => "r1"} = hd(events)
    assert List.last(events)["type"] == "RUN_FINISHED"
    assert Enum.map_join(events, &(&1["delta"] || "")) == @greeting

    tool = sse(post("/ai/agui", run_input(), [{"echo-tool-call", "f"}]))
    assert Enum.any?(tool, &(&1["type"] == "TOOL_CALL_START"))
  end

  test "AG-UI rejects non-compliant input" do
    for body <- [
          %{},
          Map.delete(run_input(), :threadId),
          %{run_input() | messages: [%{role: "user", content: "x"}]},
          %{run_input() | messages: [%{id: "1", role: "tool", content: "x"}]},
          Map.put(run_input(), :tools, [%{name: "f"}])
        ] do
      assert post("/ai/agui", body).status == 400, inspect(body)
    end

    assert get("/ai/agui").status == 405
  end
end
