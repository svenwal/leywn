defmodule Leywn.InsomniaAICollection do
  @moduledoc "The AI-focused Insomnia collection: every protocol, prefix and control header."

  import Leywn.Insomnia,
    only: [header: 2, content_type: 1, bearer: 1, json_body: 1]

  @greeting "artificial intelligence"
  @workspace "wrk_leywn_ai"
  @sse {:content_type, "text/event-stream"}
  @ndjson {:content_type, "ndjson"}
  @accept "application/json, text/event-stream"

  @jwt "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJpbnNvbW5pYSJ9.signature"

  def build(base_url) when is_binary(base_url) do
    Leywn.Insomnia.export(
      @workspace,
      "Leywn AI",
      "Mock LLM, MCP, A2A and AG-UI endpoints and Leywn's MCP server. Every request tests its result.",
      base_url,
      Leywn.Insomnia.ordered(resources())
    )
  end

  defp resources do
    folders =
      [
        {"openai", "OpenAI", openai()},
        {"azure", "Azure OpenAI", azure()},
        {"mistral", "Mistral", mistral()},
        {"anthropic", "Anthropic", anthropic()},
        {"gemini", "Gemini", gemini()},
        {"ollama", "Ollama", ollama()},
        {"mcp", "MCP mocks", mcp()},
        {"a2a", "A2A", a2a()},
        {"agui", "AG-UI", agui()},
        {"auth", "JWT and API key", auth()},
        {"x402", "x402 payment", x402()},
        {"controls", "Controls and errors", controls()}
      ]

    built =
      Enum.flat_map(folders, fn {key, name, requests} ->
        folder = "fld_ai_" <> key

        [Leywn.Insomnia.folder(folder, name, @workspace)] ++
          Enum.map(requests, fn request -> request.(folder) end)
      end)

    if Leywn.MCPServer.enabled?() do
      built ++
        [Leywn.Insomnia.folder("fld_ai_server", "Leywn MCP server", @workspace)] ++
        Leywn.InsomniaMCP.requests("fld_ai_server")
    else
      built
    end
  end

  # Each helper returns a function of the folder, so that the lists below only
  # have to say what differs between requests.
  defp r(id, name, method, path, opts) do
    fn folder ->
      Leywn.Insomnia.req("req_aic_#{id}", name, method, path, folder, opts)
    end
  end

  defp post(id, name, path, body, checks, opts \\ []) do
    {headers, opts} = Keyword.pop(opts, :headers, [])

    r(
      id,
      name,
      "POST",
      path,
      [
        headers: [content_type("application/json") | headers],
        body: json_body(body),
        checks: checks
      ] ++ opts
    )
  end

  defp get(id, name, path, checks, opts \\ []),
    do: r(id, name, "GET", path, [checks: checks] ++ opts)

  defp messages, do: [%{role: "user", content: "Hi"}]
  defp chat(model, extra \\ %{}), do: Map.merge(%{model: model, messages: messages()}, extra)

  # ---- LLM providers ---------------------------------------------------------

  defp openai do
    base = "/ai/llm/openai/v1"

    tool = [
      header("echo-tool-call", "get_weather"),
      header("echo-tool-arguments", ~s({"city":"Bonn"}))
    ]

    [
      post("oa_chat", "Chat completion", base <> "/chat/completions", chat("gpt-4o"), [
        {:text, @greeting},
        {:eq, "choices[0].finish_reason", "stop"}
      ]),
      post(
        "oa_stream",
        "Chat completion, streamed",
        base <> "/chat/completions",
        chat("gpt-4o", %{stream: true}),
        [@sse, {:text, "data: [DONE]"}]
      ),
      post(
        "oa_tool",
        "Chat completion with a tool call",
        base <> "/chat/completions",
        chat("gpt-4o"),
        [{:eq, "choices[0].message.tool_calls[0].function.name", "get_weather"}],
        headers: tool
      ),
      post("oa_resp", "Responses", base <> "/responses", %{model: "gpt-4o", input: "Hi"}, [
        {:eq, "object", "response"},
        {:text, @greeting}
      ]),
      post(
        "oa_emb",
        "Embeddings",
        base <> "/embeddings",
        %{model: "text-embedding-3-small", input: "Hi", dimensions: 8},
        [{:eq, "data[0].embedding.length", 8}]
      ),
      post(
        "oa_img",
        "Image generation",
        base <> "/images/generations",
        %{prompt: "a logo", response_format: "url"},
        [{:text, "/image/png"}]
      ),
      get("oa_models", "Models", base <> "/models", [{:eq, "object", "list"}]),
      get("oa_model", "One model", base <> "/models/gpt-4o", [{:eq, "id", "gpt-4o"}])
    ]
  end

  defp azure do
    base = "/ai/llm/azure/openai/deployments/my-gpt"
    query = "?api-version=2024-10-21"

    [
      post(
        "az_chat",
        "Chat completion",
        base <> "/chat/completions" <> query,
        %{messages: messages()},
        [{:eq, "model", "my-gpt"}, {:text, @greeting}]
      ),
      post(
        "az_emb",
        "Embeddings",
        base <> "/embeddings" <> query,
        %{input: "Hi", dimensions: 4},
        [{:eq, "data[0].embedding.length", 4}]
      )
    ]
  end

  defp mistral do
    base = "/ai/llm/mistral/v1"

    [
      post(
        "ms_chat",
        "Chat completion",
        base <> "/chat/completions",
        chat("mistral-small-latest"),
        [
          {:text, @greeting}
        ]
      ),
      post(
        "ms_emb",
        "Embeddings",
        base <> "/embeddings",
        %{model: "mistral-embed", input: "Hi"},
        [
          {:eq, "data[0].embedding.length", 1024}
        ]
      ),
      get("ms_models", "Models", base <> "/models", [{:eq, "object", "list"}])
    ]
  end

  defp anthropic do
    base = "/ai/llm/anthropic/v1"
    version = [header("anthropic-version", "2023-06-01")]
    body = chat("claude-sonnet-5", %{max_tokens: 100})

    [
      post("an_msg", "Message", base <> "/messages", body, [{:text, @greeting}],
        headers: version
      ),
      post(
        "an_stream",
        "Message, streamed",
        base <> "/messages",
        Map.put(body, :stream, true),
        [@sse, {:text, "event: message_stop"}],
        headers: version
      ),
      post(
        "an_tool",
        "Message with tool use",
        base <> "/messages",
        body,
        [{:eq, "stop_reason", "tool_use"}],
        headers: version ++ [header("echo-tool-call", "get_weather")]
      ),
      post(
        "an_count",
        "Count tokens",
        base <> "/messages/count_tokens",
        chat("claude-sonnet-5"),
        [{:has, "input_tokens"}],
        headers: version
      ),
      get("an_models", "Models", base <> "/models", [{:has, "data[0].id"}], headers: version)
    ]
  end

  defp gemini do
    base = "/ai/llm/gemini/v1beta/models"
    model = base <> "/gemini-2.5-flash"
    body = %{contents: [%{role: "user", parts: [%{text: "Hi"}]}]}
    content = %{content: %{parts: [%{text: "Hi"}]}}

    [
      post("ge_gen", "generateContent", model <> ":generateContent", body, [{:text, @greeting}]),
      post(
        "ge_stream",
        "streamGenerateContent",
        model <> ":streamGenerateContent?alt=sse",
        body,
        [
          @sse,
          {:text, "STOP"}
        ]
      ),
      post("ge_count", "countTokens", model <> ":countTokens", body, [{:has, "totalTokens"}]),
      post("ge_emb", "embedContent", model <> ":embedContent", content, [
        {:eq, "embedding.values.length", 768}
      ]),
      post(
        "ge_batch",
        "batchEmbedContents",
        model <> ":batchEmbedContents",
        %{requests: [content, content]},
        [{:eq, "embeddings.length", 2}]
      ),
      get("ge_models", "Models", base, [{:has, "models[0].name"}])
    ]
  end

  defp ollama do
    base = "/ai/llm/ollama/api"

    [
      post("ol_chat", "Chat (NDJSON stream)", base <> "/chat", chat("llama3.2"), [
        @ndjson,
        {:text, "\"done\":true"}
      ]),
      post("ol_once", "Chat, not streamed", base <> "/chat", chat("llama3.2", %{stream: false}), [
        {:text, @greeting}
      ]),
      post(
        "ol_gen",
        "Generate",
        base <> "/generate",
        %{model: "llama3.2", prompt: "Hi", stream: false},
        [{:text, @greeting}]
      ),
      post("ol_emb", "Embed", base <> "/embed", %{model: "nomic-embed-text", input: "Hi"}, [
        {:eq, "embeddings.length", 1}
      ]),
      get("ol_tags", "Tags", base <> "/tags", [{:has, "models[0].name"}]),
      get("ol_version", "Version", base <> "/version", [{:has, "version"}])
    ]
  end

  # ---- Protocols -------------------------------------------------------------

  defp rpc(method, params), do: %{jsonrpc: "2.0", id: 1, method: method, params: params}

  # The 2024-11-05 transport needs a stream held open alongside each request,
  # which a request collection cannot express, so it is not listed.
  defp mcp do
    old =
      for version <- ~w(2025-03-26 2025-06-18 2025-11-25) do
        headers = [header("Accept", @accept), header("MCP-Protocol-Version", version)]
        key = String.replace(version, "-", "")

        post(
          "mcp_#{key}",
          "#{version}: tools/list",
          "/ai/mcp/#{version}",
          rpc("tools/list", %{}),
          [{:eq, "result.tools[0].name", "echo"}],
          headers: headers
        )
      end

    base = [header("Accept", @accept), header("MCP-Protocol-Version", "2025-11-25")]
    named = [header("echo-tools", "get_weather"), header("echo-response", "Sunny")]

    init = %{
      protocolVersion: "2025-11-25",
      capabilities: %{},
      clientInfo: %{name: "insomnia", version: "1.0"}
    }

    calls =
      for {id, method, params, checks} <- [
            {"init", "initialize", init, [{:eq, "result.protocolVersion", "2025-11-25"}]},
            {"call", "tools/call", %{name: "get_weather"},
             [{:eq, "result.content[0].text", "Sunny"}]},
            {"res", "resources/list", %{}, [{:has, "result.resources[0].uri"}]},
            {"read", "resources/read", %{uri: "leywn://resource/greeting"},
             [{:eq, "result.contents[0].text", "Sunny"}]},
            {"prompts", "prompts/list", %{}, [{:eq, "result.prompts[0].name", "greeting"}]},
            {"prompt", "prompts/get", %{name: "greeting"}, [{:has, "result.messages[0]"}]}
          ] do
        post("mcp_#{id}", method, "/ai/mcp/2025-11-25", rpc(method, params), checks,
          headers: base ++ named
        )
      end

    meta = %{
      "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
      "io.modelcontextprotocol/clientCapabilities" => %{}
    }

    current =
      for {id, method, check} <- [
            {"disc", "server/discover", {:eq, "result.supportedVersions[0]", "2026-07-28"}},
            {"list", "tools/list", {:eq, "result.resultType", "complete"}}
          ] do
        post(
          "mcp_new_#{id}",
          "2026-07-28: #{method}",
          "/ai/mcp/2026-07-28",
          rpc(method, %{_meta: meta}),
          [check],
          headers: [
            header("Accept", @accept),
            header("MCP-Protocol-Version", "2026-07-28"),
            header("Mcp-Method", method)
          ]
        )
      end

    [get("mcp_versions", "Supported versions", "/ai/mcp", [{:has, "versions"}])] ++
      old ++ calls ++ current
  end

  defp a2a do
    v1 = [header("A2A-Version", "1.0")]
    message = %{message: %{messageId: "m1", role: "ROLE_USER", parts: [%{text: "Hi"}]}}

    old = %{
      message: %{
        kind: "message",
        messageId: "m1",
        role: "user",
        parts: [%{kind: "text", text: "Hi"}]
      }
    }

    [
      get("a2a_card", "Agent card", "/ai/a2a/.well-known/agent-card.json", [
        {:has, "supportedInterfaces"}
      ]),
      post(
        "a2a_send",
        "SendMessage (1.0)",
        "/ai/a2a",
        rpc("SendMessage", message),
        [{:eq, "result.task.status.state", "TASK_STATE_COMPLETED"}],
        headers: v1
      ),
      post(
        "a2a_stream",
        "SendStreamingMessage (1.0)",
        "/ai/a2a",
        rpc("SendStreamingMessage", message),
        [@sse, {:text, "statusUpdate"}],
        headers: v1
      ),
      post(
        "a2a_get",
        "GetTask (1.0)",
        "/ai/a2a",
        rpc("GetTask", %{id: "task-1"}),
        [{:eq, "result.id", "task-1"}],
        headers: v1
      ),
      post("a2a_03", "message/send (0.3)", "/ai/a2a", rpc("message/send", old), [
        {:eq, "result.status.state", "completed"}
      ]),
      post(
        "a2a_rest",
        "message:send (HTTP+JSON)",
        "/ai/a2a/message:send",
        message,
        [{:has, "task.id"}],
        headers: v1
      ),
      get("a2a_tasks", "List tasks", "/ai/a2a/tasks", [{:has, "tasks[0].id"}], headers: v1),
      get(
        "a2a_missing",
        "Unknown task (404)",
        "/ai/a2a/tasks/nope",
        [{:text, "TASK_NOT_FOUND"}],
        headers: v1,
        status: 404
      )
    ]
  end

  defp run_input,
    do: %{threadId: "t1", runId: "r1", messages: [%{id: "1", role: "user", content: "Hi"}]}

  defp agui do
    [
      post("agui_text", "Run", "/ai/agui", run_input(), [@sse, {:text, "RUN_FINISHED"}]),
      post(
        "agui_tool",
        "Run with a tool call",
        "/ai/agui",
        run_input(),
        [{:text, "TOOL_CALL_START"}],
        headers: [header("echo-tool-call", "get_weather")]
      )
    ]
  end

  # ---- Prefixes and controls -------------------------------------------------

  defp auth do
    path = "/llm/openai/v1/chat/completions"
    refused = [{:has, "error"}]

    [
      post("jwt_ok", "JWT accepted", "/ai/jwt" <> path, chat("m"), [{:text, @greeting}],
        headers: [bearer(@jwt)]
      ),
      post("jwt_no", "JWT missing (401)", "/ai/jwt" <> path, chat("m"), refused, status: 401),
      post("key_ok", "API key accepted", "/ai/key-auth" <> path, chat("m"), [{:text, @greeting}],
        headers: [header("apikey", "my-key")]
      ),
      post("key_bad", "API key wrong (401)", "/ai/key-auth" <> path, chat("m"), refused,
        headers: [header("apikey", "nope")],
        status: 401
      )
    ]
  end

  # The first request stores a payment built from the quoted price; the second
  # one sends it.
  defp x402 do
    build = [
      "const quote = JSON.parse(atob(insomnia.response.headers.get('payment-required')));",
      "const accepted = quote.accepts[0];",
      "const payment = { x402Version: 2, accepted, payload: { signature: '0x' + 'a'.repeat(130),",
      "  authorization: { from: '0x' + '1'.repeat(40), to: accepted.payTo, value: accepted.amount,",
      "    validAfter: '0', validBefore: String(Math.floor(Date.now() / 1000) + 600),",
      "    nonce: '0x' + '2'.repeat(64) } } };",
      "insomnia.environment.set('x402_payment', btoa(JSON.stringify(payment)));"
    ]

    [
      get(
        "x402_quote",
        "1. Price quoted (402)",
        "/ai/x402/resource",
        [{:header, "payment-required"}],
        status: 402,
        after: build
      ),
      get(
        "x402_paid",
        "2. Paid",
        "/ai/x402/resource",
        [{:eq, "paid", true}, {:header, "payment-response"}],
        headers: [header("payment-signature", "{{ x402_payment }}")]
      )
    ]
  end

  defp controls do
    path = "/ai/llm/openai/v1/chat/completions"

    [
      post(
        "ctl_response",
        "echo-response",
        path,
        chat("m"),
        [{:eq, "choices[0].message.content", "Bonjour"}],
        headers: [header("echo-response", "Bonjour")]
      ),
      post("ctl_latency", "echo-latency", path, chat("m"), [{:text, @greeting}],
        headers: [header("echo-latency", "100-300")]
      ),
      post("ctl_usage", "echo-usage", path, chat("m"), [{:eq, "usage.total_tokens", 30}],
        headers: [header("echo-usage", "10,20")]
      ),
      post("ctl_status", "echo-status 429", path, chat("m"), [{:header, "retry-after"}],
        headers: [header("echo-status", "429")],
        status: 429
      ),
      post("ctl_invalid", "Non-compliant request (400)", path, %{model: "m"}, [{:has, "error"}],
        status: if(Leywn.AI.strict?(), do: 400, else: 200)
      )
    ]
  end
end
