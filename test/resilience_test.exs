defmodule Leywn.ResilienceTest do
  @moduledoc """
  Regression tests for ways a few small requests could exhaust the server.
  Some need a real socket, so they talk to the listener the application starts.
  """

  use ExUnit.Case, async: false
  use Plug.Test

  @opts Leywn.Router.init([])

  defp call(conn), do: Leywn.Router.call(conn, @opts)

  defp token(claims) do
    encode = &Base.url_encode64(Jason.encode!(&1), padding: false)
    "#{encode.(%{alg: "HS256"})}.#{encode.(claims)}.c2ln"
  end

  defp nested(depth), do: Enum.reduce(1..depth, 1, fn _, acc -> [acc] end)

  describe "nested JWT claims" do
    test "claims of ordinary depth are accepted" do
      conn =
        conn(:get, "/auth/jwt")
        |> put_req_header("authorization", "Bearer " <> token(%{"a" => nested(10)}))
        |> call()

      assert conn.status == 200
    end

    test "deeply nested claims are refused everywhere a token is read" do
      bearer = "Bearer " <> token(%{"a" => nested(1000)})

      for path <- ["/auth/jwt", "/auth/jwt/exchange", "/ai/jwt/llm/openai/v1/models"] do
        method = if path == "/auth/jwt/exchange", do: :post, else: :get
        conn = conn(method, path) |> put_req_header("authorization", bearer) |> call()

        assert conn.status == 401
        assert byte_size(conn.resp_body) < 1_000
      end

      form =
        URI.encode_query(%{
          "grant_type" => "urn:ietf:params:oauth:grant-type:token-exchange",
          "subject_token" => token(%{"a" => nested(1000)}),
          "subject_token_type" => "urn:ietf:params:oauth:token-type:jwt"
        })

      conn =
        conn(:post, "/auth/jwt/exchange", form)
        |> put_req_header("content-type", "application/x-www-form-urlencoded")
        |> call()

      assert conn.status == 400
    end
  end

  describe "OpenAPI documents" do
    test "servers follow the request although the document is built once" do
      for path <- ["/openapi.json", "/openapi-ai.json"], host <- ["one.test", "two.test"] do
        conn = conn(:get, path) |> Map.put(:host, host) |> call()
        spec = Jason.decode!(conn.resp_body)

        assert spec["paths"] != %{}
        assert Enum.any?(spec["servers"], &String.contains?(&1["url"], host))
      end
    end
  end

  describe "YAML" do
    test "nested lists keep their shape" do
      data = %{"a" => [[1, 2], [[3]]], "b" => [%{"c" => [[]]}], "x: y" => 1}

      assert YamlElixir.read_from_string!(Leywn.YAML.encode(data)) == data
    end

    test "an alias bomb is refused" do
      levels =
        for i <- 1..9, into: "a0: &a0\n  - x\n  - x\n" do
          "a#{i}: &a#{i}\n" <> String.duplicate("  - *a#{i - 1}\n", 9)
        end

      # Refusing it must be cheap too: many arrive at once. The process is
      # killed, failing the test, if it grows past 8 MB.
      parse =
        Task.async(fn ->
          Process.flag(:max_heap_size, %{size: 1_000_000, kill: true, error_logger: false})
          Leywn.Format.yaml(levels)
        end)

      assert {:error, _} = Task.await(parse)
      assert conn(:post, "/format/yaml", levels) |> call() |> Map.fetch!(:status) == 422
    end
  end

  describe "over a real connection" do
    setup do
      System.put_env("LEYWN_BODY_TIMEOUT_MS", "300")
      on_exit(fn -> System.delete_env("LEYWN_BODY_TIMEOUT_MS") end)
    end

    defp exchange(request) do
      port = Application.get_env(:leywn, :port, 4000)
      {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])
      :ok = :gen_tcp.send(socket, request)
      receive_until_closed(socket, "")
    end

    # Fails the test if the server keeps the connection open.
    defp receive_until_closed(socket, acc) do
      case :gen_tcp.recv(socket, 0, 4_000) do
        {:ok, data} -> receive_until_closed(socket, acc <> data)
        {:error, :closed} -> acc
      end
    end

    defp unfinished(path),
      do: "POST #{path} HTTP/1.1\r\nhost: localhost\r\ncontent-length: 1000\r\n\r\nx"

    test "an upload that never finishes is timed out" do
      for path <- [
            "/echo",
            "/format/yaml",
            "/ai/llm/openai/v1/chat/completions",
            "/auth/jwt"
          ] do
        response = exchange(unfinished(path))
        assert response =~ ~r{\AHTTP/1.1 (408|401)}, "#{path}: #{response}"
      end
    end

    test "a body nothing reads does not keep the connection open" do
      assert exchange(unfinished("/health")) =~ "connection: close"
    end

    test "a complete upload is still answered" do
      request =
        "POST /echo HTTP/1.1\r\nhost: localhost\r\nconnection: close\r\ncontent-length: 2\r\n\r\nhi"

      assert exchange(request) =~ ~s("body": "hi")
    end

    test "too deeply nested query parameters get a 400, not a 500" do
      query = "a" <> String.duplicate("[a]", 40) <> "=1"

      response =
        exchange("GET /echo?#{query} HTTP/1.1\r\nhost: localhost\r\nconnection: close\r\n\r\n")

      assert response =~ ~r{\AHTTP/1.1 400}
    end
  end
end
