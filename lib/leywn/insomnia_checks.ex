defmodule Leywn.InsomniaChecks do
  @moduledoc "Expected status and body of each fixed request in the main collection."

  @greeting "artificial intelligence"
  @hello "Hello, Leywn!"
  @sha256 Base.encode16(:crypto.hash(:sha256, @hello), case: :lower)
  @md5 Base.encode16(:crypto.hash(:md5, @hello), case: :lower)

  # What the chaos endpoint may legitimately answer with.
  @chaos [200, 400, 401, 403, 404, 408, 409, 422, 429, 500, 502, 503, 504]

  @doc "Options for `Leywn.Insomnia.req/6`."
  def for_request(id), do: Map.get(table(), id, [])

  defp ok(checks), do: [checks: checks]
  defp status(code, checks \\ []), do: [status: code, checks: checks]
  defp plain(text), do: ok([{:body, text}])
  defp image(type), do: ok([{:content_type, "image/" <> type}])
  defp echo(method), do: ok([{:eq, "method", method}, {:has, "headers"}])
  defp authed(type), do: ok([{:eq, "authenticated", true}, {:eq, "auth_type", type}])
  defp refused, do: status(401, [{:eq, "authenticated", false}])

  defp table do
    %{
      # Utility
      "req_health" => ok([{:eq, "status", "ok"}, {:has, "version"}]),
      "req_delay_500" => ok([{:eq, "delayed_ms", 500}]),
      "req_delay_0" => ok([{:eq, "delayed_ms", 0}]),
      "req_stream_5" => ok([{:content_type, "ndjson"}, {:text, "\"line\":5"}]),
      "req_status_200" => ok([{:eq, "status", 200}]),
      "req_status_404" => status(404, [{:eq, "status", 404}]),
      "req_status_418" => status(418, [{:eq, "status", 418}]),
      "req_status_500" => status(500, [{:eq, "status", 500}]),
      "req_img_png" => image("png"),
      "req_img_jpeg" => image("jpeg"),
      "req_img_gif" => image("gif"),
      "req_img_webp" => image("webp"),
      "req_img_svg" => image("svg+xml"),
      "req_img_color" => image("png"),
      "req_img_color_sz" => image("png"),
      "req_collection" => ok([{:eq, "_type", "export"}]),
      # Echo
      "req_echo_get" => echo("GET"),
      "req_echo_post" => ok([{:eq, "method", "POST"}, {:text, "world"}]),
      "req_echo_put" => echo("PUT"),
      "req_echo_patch" => echo("PATCH"),
      "req_echo_del" => echo("DELETE"),
      "req_echo_sub" => ok([{:eq, "path", "/echo/some/sub/path"}]),
      "req_anything" => ok([{:eq, "path", "/anything"}]),
      "req_anything_s" => ok([{:eq, "path", "/anything/foo/bar"}]),
      # Chaos: random by design, so only the range of outcomes can be checked
      "req_chaos_default" => status(@chaos),
      "req_chaos_headers" => status(@chaos),
      "req_chaos_path" => status(@chaos),
      "req_chaos_high" => status(@chaos),
      "req_chaos_latency" => ok([{:eq, "method", "GET"}]),
      "req_chaos_errors" => status(@chaos -- [200]),
      "req_chaos_mangled" => ok([]),
      # Auth
      "req_basic_default" => authed("basic-auth"),
      "req_basic_wrong" => refused(),
      "req_basic_custom" => ok([{:eq, "username", "alice"}]),
      "req_apikey_default" => authed("api-key"),
      "req_apikey_missing" => refused(),
      "req_apikey_custom" => ok([{:eq, "header", "X-Token"}]),
      "req_jwt" => ok([{:eq, "claims.sub", "user123"}]),
      "req_jwt_exchange" => ok([{:has, "exchanged_token"}, {:eq, "claims.iss", "leywn"}]),
      "req_jwt_exchange_rfc8693" => ok([{:has, "access_token"}, {:eq, "token_type", "Bearer"}]),
      "req_mtls_getcert" => ok([{:text, "BEGIN CERTIFICATE"}]),
      # 401 unless the client certificate has been configured in Insomnia
      "req_mtls" => status([200, 401], [{:has, "authenticated"}]),
      # Random
      "req_random_all" => ok([{:has, "int"}, {:has, "uuid"}, {:has, "email"}]),
      "req_random_int" => ok([{:has, "value"}]),
      "req_random_int_r" =>
        ok([
          {:js, "value is within -100..100", "Math.abs(insomnia.response.json().value) <= 100"}
        ]),
      "req_random_uint" =>
        ok([{:js, "value is not negative", "insomnia.response.json().value >= 0"}]),
      "req_random_lorem" => ok([{:has, "paragraphs[0]"}]),
      "req_random_lorem3" => ok([{:eq, "paragraphs.length", 3}]),
      "req_random_name" => ok([{:has, "name"}]),
      "req_random_email" => ok([{:text, "@"}]),
      "req_random_color" => ok([{:has, "hex"}]),
      "req_uuid" => ok([{:eq, "uuid.length", 36}]),
      "req_guuid" => ok([{:text, "{"}]),
      # Info
      "req_ip" => ok([{:has, "ipv4"}]),
      "req_ip_v4" => ok([{:has, "ipv4"}]),
      "req_ip_v6" => ok([{:has, "ipv6"}]),
      "req_date" => ok([{:eq, "timezone", "UTC"}]),
      "req_date_tz" => ok([{:eq, "timezone", "America/New_York"}]),
      "req_time" => ok([{:eq, "timezone", "UTC"}]),
      "req_time_tz" => ok([{:eq, "timezone", "Europe/Berlin"}]),
      # Format
      "req_fmt_json" => ok([{:eq, "nested.z", 26}, {:text, "\n  "}]),
      "req_fmt_yaml" => ok([{:text, "name: Bob"}]),
      "req_fmt_xml" => ok([{:text, "<name>"}, {:text, "Alice"}]),
      "req_fmt_camel" => plain("myVariableName"),
      "req_fmt_kebab" => plain("my-variable-name"),
      "req_fmt_snake" => plain("my_variable_name"),
      "req_fmt_upper" => plain("HELLO WORLD"),
      "req_fmt_lower" => plain("hello world"),
      "req_fmt_collapse" => ok([{:text, "line one"}, {:text, "line three"}]),
      # Codec
      "req_enc_b64" => plain("SGVsbG8sIExleXduIQ=="),
      "req_dec_b64" => plain(@hello),
      "req_enc_hex" => plain("48656c6c6f2c204c6579776e21"),
      "req_dec_hex" => plain(@hello),
      "req_enc_url" => ok([{:text, "hello%20world"}]),
      "req_dec_url" => plain("hello world & foo=bar"),
      "req_enc_rot13" => plain("Uryyb, Yrlja!"),
      "req_dec_rot13" => plain(@hello),
      "req_dec_jwt" => ok([{:eq, "payload.sub", "user123"}]),
      # Hash
      "req_hash_sha256" => ok([{:eq, "hash", @sha256}]),
      "req_hash_md5" => ok([{:eq, "hash", @md5}]),
      # Mocks
      "req_mocks_index" => ok([{:has, "mocks"}]),
      # AI
      "req_ai_openai" => ok([{:text, @greeting}, {:eq, "object", "chat.completion"}]),
      "req_ai_openai_key" => ok([{:content_type, "text/event-stream"}, {:text, "[DONE]"}]),
      "req_ai_anthropic" => ok([{:text, @greeting}, {:eq, "stop_reason", "end_turn"}]),
      "req_ai_gemini" => ok([{:text, @greeting}]),
      "req_ai_ollama" => ok([{:content_type, "ndjson"}, {:text, "\"done\":true"}]),
      "req_ai_mcp" => ok([{:eq, "result.tools[0].name", "get_weather"}]),
      "req_ai_a2a" => ok([{:eq, "result.task.status.state", "TASK_STATE_COMPLETED"}]),
      "req_ai_agui" => ok([{:text, "RUN_FINISHED"}, {:text, "Bonjour"}]),
      "req_ai_x402" => status(402, [{:header, "payment-required"}])
    }
  end
end
