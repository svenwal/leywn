defmodule Leywn.Body do
  @default_timeout_ms 10_000

  defmodule Timeout do
    @moduledoc false
    defexception message: "request body was not received in time", plug_status: 408
  end

  @doc """
  `Plug.Conn.read_body/2` with a deadline for the body as a whole.

  Cowboy returns an empty chunk each time its read period passes and Plug simply
  asks again, so a client that trickles its upload was never timed out and held
  a connection slot for as long as it liked. Raises `Leywn.Body.Timeout` (408)
  after `LEYWN_BODY_TIMEOUT_MS` milliseconds.
  """
  def receive_body(%{adapter: {Plug.Cowboy.Conn = adapter, req}} = conn, max_bytes) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms()
    {tag, body, req} = collect(req, max_bytes, deadline, [], 0)
    {tag, body, %{conn | adapter: {adapter, req}}}
  end

  # Plug.Test connections have no socket to wait on.
  def receive_body(conn, max_bytes), do: Plug.Conn.read_body(conn, length: max_bytes)

  def timeout_ms do
    case Integer.parse(System.get_env("LEYWN_BODY_TIMEOUT_MS") || "") do
      {ms, ""} when ms > 0 -> ms
      _ -> @default_timeout_ms
    end
  end

  defp collect(req, max_bytes, deadline, acc, size) do
    left = deadline - System.monotonic_time(:millisecond)
    if left <= 0, do: raise(Timeout)

    opts = %{length: max(min(max_bytes - size, 65_536), 1), period: min(left, 1_000)}

    {state, data, req} = :cowboy_req.read_body(req, opts)
    acc = [acc | data]
    size = size + byte_size(data)

    cond do
      size > max_bytes -> {:more, IO.iodata_to_binary(acc), req}
      state == :ok -> {:ok, IO.iodata_to_binary(acc), req}
      true -> collect(req, max_bytes, deadline, acc, size)
    end
  end

  def read(conn, max_bytes) when is_integer(max_bytes) and max_bytes >= 0 do
    case receive_body(conn, max_bytes) do
      {:ok, body, conn} ->
        {body_info(body, truncated: false), conn}

      {:more, partial, conn} ->
        {body_info(partial, truncated: true), conn}

      {:error, _reason} ->
        {%{present: false, bytes: 0, truncated: false, included: false, reason: "read_error"},
         conn}
    end
  end

  defp body_info(body, truncated: truncated?) do
    bytes = byte_size(body)
    present? = bytes > 0
    utf8? = present? and String.valid?(body)

    included? = utf8?

    %{
      present: present?,
      bytes: bytes,
      truncated: truncated?,
      utf8: utf8?,
      included: included?,
      body: if(included?, do: body, else: nil),
      reason:
        cond do
          not present? -> nil
          not utf8? -> "binary_or_invalid_utf8"
          truncated? -> "truncated"
          true -> nil
        end
    }
  end
end
