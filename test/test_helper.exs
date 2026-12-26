defmodule Leywn.AIHelpers do
  import Plug.Test
  import Plug.Conn

  def call(method, path, body \\ nil, headers \\ []) do
    body = if is_map(body) or is_list(body), do: Jason.encode!(body), else: body
    conn = conn(method, path, body)
    conn = if body, do: put_req_header(conn, "content-type", "application/json"), else: conn

    headers
    |> Enum.reduce(conn, fn {k, v}, conn -> put_req_header(conn, k, v) end)
    |> Leywn.Router.call(Leywn.Router.init([]))
  end

  def post(path, body, headers \\ []), do: call(:post, path, body, headers)
  def get(path, headers \\ []), do: call(:get, path, nil, headers)
  def json(conn), do: Jason.decode!(conn.resp_body)
  def header(conn, name), do: conn |> get_resp_header(name) |> List.first()

  @doc "The decoded `data:` payloads of an SSE response, `[DONE]` kept as a string."
  def sse(conn) do
    for "data: " <> data <- String.split(conn.resp_body, "\n") do
      if data == "[DONE]", do: data, else: Jason.decode!(data)
    end
  end

  def jwt do
    part = &Base.url_encode64(Jason.encode!(&1), padding: false)
    part.(%{alg: "HS256"}) <> "." <> part.(%{sub: "tester"}) <> ".signature"
  end

  def chat(extra \\ %{}),
    do: Map.merge(%{model: "m", messages: [%{role: "user", content: "hi"}]}, extra)
end

ExUnit.start()
