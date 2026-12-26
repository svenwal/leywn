defmodule Leywn.AI.A2A do
  @moduledoc """
  An Agent2Agent agent, speaking protocol 1.0 (JSON-RPC and HTTP+JSON) and
  0.3 (JSON-RPC).

  No tasks are stored: every task the mock hands out has an id starting with
  `task-`, and any such id is answered as a finished task. Push notifications
  are refused, so the server never calls out to a caller-supplied URL.
  """

  import Plug.Conn
  alias Leywn.AI.Input

  @methods_10 %{
    "SendMessage" => :send,
    "SendStreamingMessage" => :send_stream,
    "GetTask" => :get,
    "ListTasks" => :list,
    "CancelTask" => :cancel,
    "SubscribeToTask" => :subscribe,
    "CreateTaskPushNotificationConfig" => :push,
    "GetTaskPushNotificationConfig" => :push,
    "ListTaskPushNotificationConfigs" => :push,
    "DeleteTaskPushNotificationConfig" => :push,
    "GetExtendedAgentCard" => :card
  }

  @methods_03 %{
    "message/send" => :send,
    "message/stream" => :send_stream,
    "tasks/get" => :get,
    "tasks/cancel" => :cancel,
    "tasks/resubscribe" => :subscribe,
    "tasks/pushNotificationConfig/set" => :push,
    "tasks/pushNotificationConfig/get" => :push,
    "tasks/pushNotificationConfig/list" => :push,
    "tasks/pushNotificationConfig/delete" => :push,
    "agent/getAuthenticatedExtendedCard" => :card
  }

  # code, HTTP status, gRPC status name, reason
  @errors %{
    params: {-32602, 400, "INVALID_ARGUMENT", "INVALID_PARAMS"},
    method: {-32601, 404, "NOT_FOUND", "METHOD_NOT_FOUND"},
    task: {-32001, 404, "NOT_FOUND", "TASK_NOT_FOUND"},
    push: {-32003, 400, "UNIMPLEMENTED", "PUSH_NOTIFICATION_NOT_SUPPORTED"},
    version: {-32009, 400, "UNIMPLEMENTED", "VERSION_NOT_SUPPORTED"}
  }

  def handle(%{path: [".well-known", file]} = req)
      when file in ["agent-card.json", "agent.json"] do
    if req.method == "GET",
      do: {:json, 200, card(req)},
      else: {:error, 405, "Method not allowed"}
  end

  def handle(%{path: [], method: "POST"} = req), do: json_rpc(req)
  def handle(%{path: []}), do: {:error, 405, "Method not allowed"}
  def handle(req), do: rest(req)

  defp requested_version(req) do
    List.first(get_req_header(req.conn, "a2a-version")) || req.conn.query_params["A2A-Version"]
  end

  # ---- JSON-RPC --------------------------------------------------------------

  defp json_rpc(%{json: %{"method" => method} = msg} = req) when is_binary(method) do
    id = msg["id"]

    {version, op} =
      cond do
        op = @methods_10[method] -> {"1.0", op}
        op = @methods_03[method] -> {"0.3", op}
        true -> {nil, nil}
      end

    requested = requested_version(req)
    params = if is_map(msg["params"]), do: msg["params"], else: %{}

    cond do
      req.strict and (msg["jsonrpc"] != "2.0" or not (is_binary(id) or is_integer(id))) ->
        {:json, 200,
         %{jsonrpc: "2.0", id: nil, error: %{code: -32600, message: "Invalid Request"}}}

      op == nil ->
        rpc_error(id, :method, "Method not found")

      # A missing header means 0.3, per the 1.0 specification.
      req.strict and (requested || "0.3") != version ->
        rpc_error(id, :version, "#{method} requires A2A-Version #{version}")

      true ->
        case operation(req, version, op, params) do
          {:ok, result} ->
            {:json, 200, %{jsonrpc: "2.0", id: id, result: result}}

          {:events, events} ->
            {:sse, Enum.map(events, &{nil, %{jsonrpc: "2.0", id: id, result: &1}})}

          {:error, kind, message} ->
            rpc_error(id, kind, message)
        end
    end
  end

  defp json_rpc(req) do
    id = Input.get(req.json, "id")
    {:json, 200, %{jsonrpc: "2.0", id: id, error: %{code: -32600, message: "Invalid Request"}}}
  end

  defp rpc_error(id, kind, message) do
    {code, _, _, _} = @errors[kind]
    {:json, 200, %{jsonrpc: "2.0", id: id, error: %{code: code, message: message}}}
  end

  # ---- HTTP+JSON -------------------------------------------------------------

  defp rest(req) do
    case rest_route(req.method, req.path) do
      nil ->
        {:error, 404, "Unknown endpoint"}

      {op, params} ->
        requested = requested_version(req)

        cond do
          req.strict and requested != "1.0" ->
            rest_error(:version, "The HTTP+JSON binding requires A2A-Version 1.0")

          true ->
            params =
              if req.method == "POST" and is_map(req.json),
                do: Map.merge(req.json, params),
                else: params

            case operation(req, "1.0", op, params) do
              {:ok, result} -> {:json, 200, result}
              {:events, events} -> {:sse, Enum.map(events, &{nil, &1})}
              {:error, kind, message} -> rest_error(kind, message)
            end
        end
    end
  end

  defp rest_route("POST", ["message:send"]), do: {:send, %{}}
  defp rest_route("POST", ["message:stream"]), do: {:send_stream, %{}}
  defp rest_route("GET", ["tasks"]), do: {:list, %{}}
  defp rest_route("GET", ["extendedAgentCard"]), do: {:card, %{}}

  defp rest_route(method, ["tasks", target]) do
    case {method, String.split(target, ":")} do
      {"GET", [id]} -> {:get, %{"id" => id}}
      {"POST", [id, "cancel"]} -> {:cancel, %{"id" => id}}
      {m, [id, "subscribe"]} when m in ["GET", "POST"] -> {:subscribe, %{"id" => id}}
      _ -> nil
    end
  end

  defp rest_route(_, ["tasks", _, "pushNotificationConfigs" | _]), do: {:push, %{}}
  defp rest_route(_, _), do: nil

  defp rest_error(kind, message) do
    {_, status, name, reason} = @errors[kind]

    detail = %{
      "@type": "type.googleapis.com/google.rpc.ErrorInfo",
      reason: reason,
      domain: "a2a-protocol.org"
    }

    {:json, status, %{error: %{code: status, status: name, message: message, details: [detail]}}}
  end

  # ---- Operations ------------------------------------------------------------

  defp operation(req, version, op, params) when op in [:send, :send_stream] do
    case Input.validate(req, params, [
           {"message", :required, {:custom, &message(&1, &2, version)}}
         ]) do
      :ok ->
        sent = Input.get(params, "message")
        context = Input.string(sent, "contextId", Input.id("ctx-"))
        task = task(req, version, Input.id("task-"), context)

        if op == :send do
          {:ok, if(version == "1.0", do: %{task: task}, else: task)}
        else
          {:events, events(version, task)}
        end

      {:error, _, message} ->
        {:error, :params, message}
    end
  end

  defp operation(req, version, op, params) when op in [:get, :cancel, :subscribe] do
    case Input.get(params, "id") do
      "task-" <> _ = id when byte_size(id) <= 128 ->
        task = task(req, version, id, "ctx-" <> String.replace_prefix(id, "task-", ""))

        case op do
          :get -> {:ok, task}
          :cancel -> {:ok, put_in(task.status.state, state(version, :canceled))}
          :subscribe -> {:events, events(version, task)}
        end

      id when is_binary(id) ->
        {:error, :task, "Task not found"}

      _ ->
        {:error, :params, "id: field is required"}
    end
  end

  defp operation(req, version, :list, _) do
    task = task(req, version, Input.id("task-"), Input.id("ctx-"))
    {:ok, %{tasks: [task], nextPageToken: "", pageSize: 50, totalSize: 1}}
  end

  defp operation(_, _, :push, _), do: {:error, :push, "Push notifications are not supported"}
  defp operation(req, _, :card, _), do: {:ok, card(req)}

  defp message(value, name, "1.0") do
    Input.check(
      {:object,
       [
         {"messageId", :required, :string},
         {"role", :required, {:enum, ["ROLE_USER", "ROLE_AGENT"]}},
         {"parts", :required, {:nonempty, {:custom, &part_10/2}}}
       ]},
      value,
      name
    )
  end

  defp message(value, name, "0.3") do
    Input.check(
      {:object,
       [
         {"kind", :required, {:enum, ["message"]}},
         {"messageId", :required, :string},
         {"role", :required, {:enum, ["user", "agent"]}},
         {"parts", :required, {:nonempty, {:custom, &part_03/2}}}
       ]},
      value,
      name
    )
  end

  defp part_10(value, name) when is_map(value) do
    if Enum.count(~w(text raw url data), &Map.has_key?(value, &1)) == 1,
      do: Input.check({:object, [{"text", :optional, :text}]}, value, name),
      else: Input.fail(name, "must hold exactly one of text, raw, url or data")
  end

  defp part_10(_, name), do: Input.fail(name, "must be an object")

  defp part_03(%{"kind" => "text"} = v, n),
    do: Input.check({:object, [{"text", :required, :text}]}, v, n)

  defp part_03(%{"kind" => "file"} = v, n),
    do: Input.check({:object, [{"file", :required, :object}]}, v, n)

  defp part_03(%{"kind" => "data"} = v, n),
    do: Input.check({:object, [{"data", :required, :object}]}, v, n)

  defp part_03(_, name), do: Input.fail(name, "kind must be one of text, file, data")

  defp state("1.0", state), do: "TASK_STATE_" <> String.upcase(to_string(state))
  defp state("0.3", state), do: to_string(state)

  defp text_part("1.0", text), do: %{text: text}
  defp text_part("0.3", text), do: %{kind: "text", text: text}

  defp task(req, version, id, context) do
    task = %{
      id: id,
      contextId: context,
      status: %{state: state(version, :completed), timestamp: Input.timestamp()},
      artifacts: [
        %{
          artifactId: "artifact-" <> String.replace_prefix(id, "task-", ""),
          name: "response",
          parts: [text_part(version, Input.text(req))]
        }
      ]
    }

    if version == "0.3", do: Map.put(task, :kind, "task"), else: task
  end

  defp events(version, task) do
    [artifact] = task.artifacts
    ref = %{taskId: task.id, contextId: task.contextId}

    started =
      task
      |> Map.put(:status, %{task.status | state: state(version, :working)})
      |> Map.delete(:artifacts)

    update = Map.merge(ref, %{artifact: artifact, lastChunk: true})
    finished = Map.put(ref, :status, task.status)

    case version do
      "1.0" ->
        [%{task: started}, %{artifactUpdate: update}, %{statusUpdate: finished}]

      "0.3" ->
        [
          started,
          Map.put(update, :kind, "artifact-update"),
          Map.merge(finished, %{kind: "status-update", final: true})
        ]
    end
  end

  # ---- Agent card ------------------------------------------------------------

  # One card for both protocol versions: 1.0 reads supportedInterfaces, 0.3
  # reads url, protocolVersion and preferredTransport.
  defp card(req) do
    base = String.replace(req.conn.request_path, ~r{/(\.well-known/[^/]+|extendedAgentCard)$}, "")
    url = Leywn.Servers.base_url(req.conn) <> base

    card = %{
      name: "Leywn mock agent",
      description: "Answers every message with a canned response.",
      version: to_string(Application.spec(:leywn, :vsn)),
      protocolVersion: "0.3.0",
      url: url,
      preferredTransport: "JSONRPC",
      supportedInterfaces: [
        %{url: url, protocolBinding: "JSONRPC", protocolVersion: "1.0"},
        %{url: url, protocolBinding: "HTTP+JSON", protocolVersion: "1.0"},
        %{url: url, protocolBinding: "JSONRPC", protocolVersion: "0.3"}
      ],
      capabilities: %{streaming: true, pushNotifications: false, extendedAgentCard: true},
      defaultInputModes: ["text/plain"],
      defaultOutputModes: ["text/plain"],
      skills: [
        %{id: "echo", name: "Echo", description: "Returns echo-response", tags: ["mock"]}
      ]
    }

    case req.mode do
      :jwt ->
        Map.merge(card, %{
          securitySchemes: %{
            bearer: %{
              type: "http",
              scheme: "bearer",
              httpAuthSecurityScheme: %{scheme: "Bearer", bearerFormat: "JWT"}
            }
          },
          securityRequirements: [%{schemes: %{bearer: %{list: []}}}],
          security: [%{bearer: []}]
        })

      :key ->
        Map.merge(card, %{
          securitySchemes: %{
            apikey: %{
              type: "apiKey",
              in: "header",
              name: "apikey",
              apiKeySecurityScheme: %{location: "header", name: "apikey"}
            }
          },
          securityRequirements: [%{schemes: %{apikey: %{list: []}}}],
          security: [%{apikey: []}]
        })

      _ ->
        card
    end
  end
end
