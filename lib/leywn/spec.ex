defmodule Leywn.Spec do
  @moduledoc """
  The served OpenAPI documents.

  They are large and only their `servers` list depends on the request, so each
  is built and encoded once and the list is spliced in per request. Building
  them per request let a few dozen concurrent downloads exhaust memory.
  """

  @placeholder "__leywn_servers__"
  @variants [:full, :ai]

  @doc "Builds both documents. Called at startup, so no request pays for it."
  def warm, do: Enum.each(@variants, &parts/1)

  @doc "The encoded document as iodata, listing `servers`."
  def render(variant, servers) when variant in @variants do
    {head, tail} = parts(variant)

    # One level down in the pretty-printed document. JSON strings cannot hold a
    # raw newline, so every newline here is formatting.
    encoded = servers |> Jason.encode!(pretty: true) |> String.replace("\n", "\n  ")

    [head, encoded, tail]
  end

  defp parts(variant) do
    with nil <- :persistent_term.get({__MODULE__, variant}, nil) do
      [head, tail] =
        variant
        |> build()
        |> Map.put("servers", @placeholder)
        |> Jason.encode!(pretty: true)
        |> String.split(~s("#{@placeholder}"))

      :persistent_term.put({__MODULE__, variant}, {head, tail})
      {head, tail}
    end
  end

  defp build(:full), do: Leywn.AI.OpenAPI.expand(source())
  # `ai_only` copies `servers`, so the key has to exist before `parts/1` replaces it.
  defp build(:ai), do: source() |> Map.put("servers", []) |> Leywn.AI.OpenAPI.ai_only()

  defp source do
    Application.app_dir(:leywn, "priv/openapi.json")
    |> File.read!()
    |> Jason.decode!()
  end
end
