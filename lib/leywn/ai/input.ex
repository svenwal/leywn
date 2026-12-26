defmodule Leywn.AI.Input do
  @moduledoc """
  Reading what a caller sends: the `echo-*` control headers with their limits,
  the small validation vocabulary used for strict mode, and helpers that every
  protocol shares.

  Headers cannot carry line breaks, so text headers may be percent-encoded.
  """

  import Plug.Conn

  @default_text "Hello, I am an artificial intelligence"
  @max_text 4_096
  @max_list_items 50
  @max_item 128
  @max_latency 30_000
  @max_usage 10_000_000

  def default_text, do: @default_text

  def int_env(var, default) do
    case Integer.parse(System.get_env(var) || "") do
      {n, ""} when n >= 0 -> n
      _ -> default
    end
  end

  @doc "The response text: `echo-response`, or the standard greeting."
  def text(req), do: req.echo[:response] || @default_text

  def controls(conn, req) do
    with {:ok, response} <- text_header(conn, "echo-response"),
         {:ok, tool} <- tool_call(conn),
         {:ok, usage} <- usage(conn),
         {:ok, tools} <- list_header(conn, "echo-tools"),
         {:ok, resources} <- list_header(conn, "echo-resources"),
         {:ok, prompts} <- list_header(conn, "echo-prompts"),
         {:ok, latency} <- latency(conn),
         {:ok, status} <- status(conn) do
      echo = %{
        response: response,
        tool: tool,
        usage: usage,
        tools: tools,
        resources: resources,
        prompts: prompts
      }

      {:ok, %{req | echo: echo, latency: latency, force_status: status}}
    end
  end

  defp header(conn, name), do: conn |> get_req_header(name) |> List.first()

  defp text_header(conn, name) do
    case header(conn, name) do
      value when value in [nil, ""] ->
        {:ok, nil}

      value ->
        decoded = percent_decode(value)

        cond do
          byte_size(decoded) > @max_text -> invalid(name, "exceeds #{@max_text} bytes")
          not String.valid?(decoded) -> invalid(name, "is not valid UTF-8")
          true -> {:ok, decoded}
        end
    end
  end

  # "100% sure" is a perfectly good response text, so a stray percent sign is
  # taken literally rather than rejected.
  defp percent_decode(value) do
    URI.decode(value)
  rescue
    ArgumentError -> value
  end

  defp list_header(conn, name) do
    with {:ok, value} when is_binary(value) <- text_header(conn, name) do
      items = value |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))

      cond do
        length(items) > @max_list_items ->
          invalid(name, "has more than #{@max_list_items} entries")

        Enum.any?(items, &(byte_size(&1) > @max_item)) ->
          invalid(name, "has an entry longer than #{@max_item} bytes")

        true ->
          {:ok, Enum.uniq(items)}
      end
    end
  end

  defp tool_call(conn) do
    with {:ok, name} <- text_header(conn, "echo-tool-call"),
         {:ok, args} <- text_header(conn, "echo-tool-arguments") do
      cond do
        name == nil ->
          {:ok, nil}

        not Regex.match?(~r/\A[A-Za-z0-9_.\-]{1,128}\z/, name) ->
          invalid("echo-tool-call", "is not a valid tool name")

        true ->
          case Jason.decode(args || "{}") do
            {:ok, map} when is_map(map) ->
              if Leywn.Shape.deeper_than?(map, 32),
                do: invalid("echo-tool-arguments", "is nested too deeply"),
                else: {:ok, %{name: name, args: map}}

            _ ->
              invalid("echo-tool-arguments", "must be a JSON object")
          end
      end
    end
  end

  defp usage(conn) do
    case header(conn, "echo-usage") do
      nil ->
        {:ok, nil}

      value ->
        case value |> String.split(",") |> Enum.map(&integer(String.trim(&1), 0, @max_usage)) do
          [input, output] when is_integer(input) and is_integer(output) ->
            {:ok, {input, output}}

          _ ->
            invalid("echo-usage", "must be <input>,<output> with each 0..#{@max_usage}")
        end
    end
  end

  defp latency(conn) do
    case header(conn, "echo-latency") do
      nil ->
        {:ok, nil}

      value ->
        bounds = value |> String.split("-") |> Enum.map(&integer(&1, 0, @max_latency))

        case bounds do
          [ms] when is_integer(ms) ->
            {:ok, {ms, ms}}

          [low, high] when is_integer(low) and is_integer(high) and low <= high ->
            {:ok, {low, high}}

          _ ->
            invalid("echo-latency", "must be <ms> or <min>-<max> with each 0..#{@max_latency}")
        end
    end
  end

  defp status(conn) do
    case header(conn, "echo-status") do
      nil ->
        {:ok, nil}

      value ->
        case integer(value, 400, 599) do
          nil -> invalid("echo-status", "must be a status code from 400 to 599")
          status -> {:ok, status}
        end
    end
  end

  defp integer(value, min, max) do
    case Integer.parse(value) do
      {n, ""} when n >= min and n <= max -> n
      _ -> nil
    end
  end

  defp invalid(name, what), do: {:error, 400, "Header #{name} #{what}"}

  # ---- Shared generation helpers --------------------------------------------

  def id(prefix), do: prefix <> Base.encode16(:crypto.strong_rand_bytes(12), case: :lower)

  def now, do: System.system_time(:second)

  def timestamp, do: DateTime.utc_now() |> DateTime.to_iso8601()

  @doc "`{input_tokens, output_tokens}`: the `echo-usage` header or a rough estimate."
  def tokens(req, output) do
    req.echo[:usage] || {estimate(req.raw), estimate(output)}
  end

  def estimate(text), do: div(byte_size(text) + 3, 4)

  @doc "Split text into at most 64 pieces at word boundaries, for streaming."
  def chunks(text) do
    words = ~r/\s*\S+\s*|\s+/u |> Regex.scan(text) |> Enum.map(&hd/1)
    size = max(div(length(words) + 63, 64), 1)
    words |> Enum.chunk_every(size) |> Enum.map(&Enum.join/1)
  end

  @doc "Field access that tolerates any shape, for non-strict mode."
  def get(map, key) when is_map(map), do: Map.get(map, key)
  def get(_, _), do: nil

  def string(map, key, default) do
    case get(map, key) do
      value when is_binary(value) and value != "" and byte_size(value) <= 256 -> value
      _ -> default
    end
  end

  def last(list) when is_list(list), do: List.last(list)
  def last(_), do: nil

  # ---- Validation ------------------------------------------------------------

  @doc """
  Run `rules` against a JSON object in strict mode; always `:ok` otherwise.

  A rule is `{field, :required | :optional, type}`. Unknown fields are allowed
  so that newer client libraries keep working.
  """
  def validate(%{strict: false}, _value, _rules), do: :ok
  def validate(_req, value, rules), do: object(value, rules, "")

  def object(value, rules, path) when is_map(value) do
    Enum.reduce_while(rules, :ok, fn {field, presence, type}, :ok ->
      name = if path == "", do: field, else: "#{path}.#{field}"

      result =
        case Map.fetch(value, field) do
          {:ok, nil} when presence == :optional -> :ok
          {:ok, v} -> check(type, v, name)
          :error when presence == :optional -> :ok
          :error -> {:error, 400, "#{name}: field is required"}
        end

      if result == :ok, do: {:cont, :ok}, else: {:halt, result}
    end)
  end

  def object(_, _, ""), do: {:error, 400, "Request body must be a JSON object"}
  def object(_, _, path), do: {:error, 400, "#{path}: must be an object"}

  def check(:any, _, _), do: :ok
  def check(:string, v, _) when is_binary(v) and v != "", do: :ok
  def check(:string, _, n), do: fail(n, "must be a non-empty string")
  def check(:text, v, _) when is_binary(v), do: :ok
  def check(:text, _, n), do: fail(n, "must be a string")
  def check(:boolean, v, _) when is_boolean(v), do: :ok
  def check(:boolean, _, n), do: fail(n, "must be a boolean")
  def check(:object, v, _) when is_map(v), do: :ok
  def check(:object, _, n), do: fail(n, "must be an object")
  def check(:list, v, _) when is_list(v), do: :ok
  def check(:list, _, n), do: fail(n, "must be an array")

  def check({:integer, min, max}, v, _) when is_integer(v) and v >= min and v <= max, do: :ok
  def check({:integer, min, max}, _, n), do: fail(n, "must be an integer from #{min} to #{max}")
  def check({:number, min, max}, v, _) when is_number(v) and v >= min and v <= max, do: :ok
  def check({:number, min, max}, _, n), do: fail(n, "must be a number from #{min} to #{max}")

  def check({:enum, values}, v, n) do
    if v in values, do: :ok, else: fail(n, "must be one of #{Enum.join(values, ", ")}")
  end

  def check({:object, rules}, v, n), do: object(v, rules, n)

  def check({:each, type}, v, n) when is_list(v) do
    v
    |> Enum.with_index()
    |> Enum.reduce_while(:ok, fn {item, i}, :ok ->
      case check(type, item, "#{n}[#{i}]") do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  def check({:each, _}, _, n), do: fail(n, "must be an array")
  def check({:nonempty, _}, [], n), do: fail(n, "must not be empty")
  def check({:nonempty, type}, v, n), do: check({:each, type}, v, n)
  def check({:custom, fun}, v, n), do: fun.(v, n)

  def fail(name, what), do: {:error, 400, "#{name}: #{what}"}

  @doc "Content that is either a string or a list of typed parts."
  def content(v, _) when is_binary(v), do: :ok

  def content(v, name) when is_list(v) and v != [],
    do: check({:each, {:object, [{"type", :required, :string}]}}, v, name)

  def content(_, name), do: fail(name, "must be a string or a non-empty array of content parts")
end
