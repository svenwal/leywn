defmodule Leywn.Insomnia do
  @moduledoc """
  Building blocks of the Insomnia v4 exports, including the after-response
  scripts that check each request's result.

  A check is one of:

    * `{:has, path}` — the JSON body has something at `path`
    * `{:eq, path, value}` — and it equals `value`
    * `{:text, fragment}` — the body contains `fragment`
    * `{:body, text}` — the body is exactly `text`
    * `{:content_type, type}` / `{:header, name}` — response headers
    * `{:js, title, expression}` — any truthy JavaScript expression

  Paths are JavaScript accessors on the parsed body, such as `choices[0].index`.
  """

  def export(workspace_id, name, description, base_url, resources) do
    %{
      "_type" => "export",
      "__export_format" => 4,
      "__export_date" => DateTime.utc_now() |> DateTime.to_iso8601(),
      "__export_source" => "leywn",
      "resources" =>
        [
          %{
            "_id" => workspace_id,
            "_type" => "workspace",
            "parentId" => nil,
            "name" => name,
            "description" => description,
            "scope" => "collection"
          },
          %{
            "_id" => "env_" <> workspace_id,
            "_type" => "environment",
            "parentId" => workspace_id,
            "name" => "Base Environment",
            "data" => %{"base_url" => base_url}
          }
        ] ++ resources
    }
  end

  def folder(id, name, workspace_id, description \\ "") do
    %{
      "_id" => id,
      "_type" => "request_group",
      "parentId" => workspace_id,
      "name" => name,
      "description" => description
    }
  end

  @doc """
  A request. Options: `:headers`, `:body`, `:auth`, `:description`, `:status`
  (an integer or a list, default 200), `:checks`, `:before` and `:after`
  (extra script lines).
  """
  def req(id, name, method, path, parent_id, opts \\ []) do
    status = Keyword.get(opts, :status, 200)
    checks = Keyword.get(opts, :checks, [])

    request = %{
      "_id" => id,
      "_type" => "request",
      "parentId" => parent_id,
      "name" => name,
      "method" => method,
      "url" => "{{ base_url }}#{path}",
      "description" => Keyword.get(opts, :description, ""),
      "headers" => Keyword.get(opts, :headers, []),
      "body" => Keyword.get(opts, :body, %{}),
      "authentication" => Keyword.get(opts, :auth, %{}),
      "afterResponseScript" => script(status, checks, Keyword.get(opts, :after, []))
    }

    case Keyword.get(opts, :before) do
      nil -> request
      lines -> Map.put(request, "preRequestScript", Enum.join(lines, "\n"))
    end
  end

  # Requests are ordered as listed, not by name.
  def ordered(resources) do
    resources
    |> Enum.with_index()
    |> Enum.map(fn {resource, i} -> Map.put(resource, "metaSortKey", i) end)
  end

  def header(name, value), do: %{"name" => name, "value" => value}
  def content_type(type), do: header("Content-Type", type)
  def bearer(token), do: header("Authorization", "Bearer #{token}")
  def text_body(text), do: %{"mimeType" => "text/plain", "text" => text}

  def json_body(text) when is_binary(text),
    do: %{"mimeType" => "application/json", "text" => text}

  def json_body(data), do: json_body(Jason.encode!(data, pretty: true))

  # ---- After-response scripts ------------------------------------------------

  defp script(status, checks, extra) do
    expected = List.wrap(status)

    status_test =
      test(
        "status is #{Enum.join(expected, " or ")}",
        "insomnia.expect(insomnia.response.code).to.be.oneOf(#{Jason.encode!(expected)});"
      )

    Enum.join([status_test] ++ Enum.map(checks, &check/1) ++ extra, "\n")
  end

  defp test(title, line),
    do: "insomnia.test(#{Jason.encode!(title)}, () => {\n  #{line}\n});"

  @body "const body = insomnia.response.json();\n  "

  defp check({:has, path}),
    do: test("body has #{path}", @body <> "insomnia.expect(#{access(path)}).to.not.be.undefined;")

  defp check({:eq, path, value}) do
    test(
      "#{path} is #{Jason.encode!(value)}",
      @body <> "insomnia.expect(#{access(path)}).to.eql(#{Jason.encode!(value)});"
    )
  end

  defp check({:text, fragment}) do
    test(
      "body contains #{fragment}",
      "insomnia.expect(insomnia.response.text()).to.include(#{Jason.encode!(fragment)});"
    )
  end

  defp check({:body, text}) do
    test(
      "body is #{text}",
      "insomnia.expect(insomnia.response.text()).to.eql(#{Jason.encode!(text)});"
    )
  end

  defp check({:content_type, type}) do
    test(
      "content type is #{type}",
      "insomnia.expect(insomnia.response.headers.get('content-type')).to.include(#{Jason.encode!(type)});"
    )
  end

  defp check({:header, name}) do
    test(
      "has header #{name}",
      "insomnia.expect(insomnia.response.headers.get(#{Jason.encode!(name)})).to.be.ok;"
    )
  end

  defp check({:js, title, expression}),
    do: test(title, "insomnia.expect(#{expression}).to.be.ok;")

  defp access("[" <> _ = path), do: "body" <> path
  defp access(path), do: "body." <> path
end
