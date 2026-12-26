defmodule Leywn.CloseUnreadBody do
  @moduledoc """
  Closes the connection after answering a request whose body was not read.

  Cowboy would otherwise keep reading the rest of it to reuse the connection,
  and a client sending a byte now and then could hold that open indefinitely.
  """

  @behaviour Plug

  import Plug.Conn

  def init(opts), do: opts

  def call(conn, _opts) do
    register_before_send(conn, fn
      %{adapter: {Plug.Cowboy.Conn, %{has_body: true} = req}} = conn ->
        if Map.get(req, :has_read_body, false), do: conn, else: close(conn)

      conn ->
        conn
    end)
  end

  @doc "Marks an HTTP/1 response as the last on its connection. HTTP/2 has no such header."
  def close(conn) do
    if get_http_protocol(conn) in [:"HTTP/1.1", :"HTTP/1"],
      do: put_resp_header(conn, "connection", "close"),
      else: conn
  end
end
