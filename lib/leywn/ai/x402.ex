defmodule Leywn.AI.X402 do
  @moduledoc """
  A mock x402 (version 2, HTTP transport) paywall.

  Without a `PAYMENT-SIGNATURE` header the answer is `402` with the price in
  `PAYMENT-REQUIRED`. A payment that matches that price gets the resource and a
  settlement in `PAYMENT-RESPONSE`.

  Nothing is settled and no signature is verified cryptographically — only the
  shape, amount, recipient and validity window are checked. The price is quoted
  on a test network and the recipient is a burn address, so that no real money
  can be directed anywhere.
  """

  import Plug.Conn
  alias Leywn.AI.Input

  @network "eip155:84532"
  @asset "0x036CbD53842c5426634e7929541eC2318f3dCF7e"
  @pay_to "0x000000000000000000000000000000000000dEaD"
  @default_amount "10000"
  @max_header 8_192

  def check(conn) do
    with {:ok, requirements} <- requirements(conn) do
      case get_req_header(conn, "payment-signature") do
        [] -> required(conn, requirements, "PAYMENT-SIGNATURE header is required")
        [header | _] -> verify(conn, requirements, header)
      end
    end
  end

  @doc "Attach the settlement to a successful response."
  def settle(conn, %{payer: payer, signature: signature}) do
    transaction = "0x" <> Base.encode16(:crypto.hash(:sha256, signature), case: :lower)

    conn
    |> expose()
    |> put_resp_header(
      "payment-response",
      encode(%{success: true, transaction: transaction, network: @network, payer: payer})
    )
  end

  defp requirements(conn) do
    case get_req_header(conn, "echo-x402-amount") do
      [] ->
        {:ok, quote_for(@default_amount)}

      [amount | _] ->
        if Regex.match?(~r/\A[1-9][0-9]{0,19}\z/, amount),
          do: {:ok, quote_for(amount)},
          else: {:error, 400, "Header echo-x402-amount must be a positive integer", []}
    end
  end

  defp quote_for(amount) do
    %{
      "scheme" => "exact",
      "network" => @network,
      "amount" => amount,
      "asset" => @asset,
      "payTo" => @pay_to,
      "maxTimeoutSeconds" => 60,
      "extra" => %{"name" => "USDC", "version" => "2"}
    }
  end

  defp required(conn, requirements, reason, headers \\ []) do
    challenge = %{
      x402Version: 2,
      error: reason,
      resource: %{
        url: Leywn.Servers.origin(conn) <> binary_part(conn.request_path, 0, path_length(conn)),
        description: "Leywn mock paid resource",
        mimeType: "application/json"
      },
      accepts: [requirements]
    }

    {:error, 402, reason,
     [
       {"payment-required", encode(challenge)},
       {"access-control-expose-headers", "PAYMENT-REQUIRED, PAYMENT-RESPONSE"}
     ] ++ headers}
  end

  # The header has to stay well under common client limits.
  defp path_length(conn), do: min(byte_size(conn.request_path), 512)

  defp verify(conn, requirements, header) do
    with true <- byte_size(header) <= @max_header,
         {:ok, json} <- Base.decode64(header),
         {:ok, payment} when is_map(payment) <- Jason.decode(json),
         %{
           "x402Version" => version,
           "accepted" => accepted,
           "payload" => %{"signature" => signature, "authorization" => authorization}
         } <- payment,
         true <- is_map(accepted) and is_map(authorization),
         true <- hex?(signature, 130),
         %{
           "from" => from,
           "to" => to,
           "value" => value,
           "validAfter" => valid_after,
           "validBefore" => valid_before,
           "nonce" => nonce
         } <- authorization,
         true <- hex?(from, 40) and hex?(to, 40) and hex?(nonce, 64),
         {after_at, ""} <- timestamp(valid_after),
         {before_at, ""} <- timestamp(valid_before) do
      now = Input.now()

      cond do
        version != 2 ->
          failed(conn, requirements, "invalid_x402_version", from)

        Map.take(accepted, ~w(scheme network amount asset payTo)) !=
            Map.take(requirements, ~w(scheme network amount asset payTo)) ->
          failed(conn, requirements, "invalid_payment_requirements", from)

        String.downcase(to) != String.downcase(requirements["payTo"]) ->
          failed(conn, requirements, "invalid_exact_evm_payload_recipient_mismatch", from)

        value != requirements["amount"] ->
          failed(
            conn,
            requirements,
            "invalid_exact_evm_payload_authorization_value_mismatch",
            from
          )

        after_at > now ->
          failed(
            conn,
            requirements,
            "invalid_exact_evm_payload_authorization_valid_after",
            from
          )

        before_at <= now ->
          failed(
            conn,
            requirements,
            "invalid_exact_evm_payload_authorization_valid_before",
            from
          )

        true ->
          {:ok, %{payer: from, signature: signature}}
      end
    else
      _ -> {:error, 400, "PAYMENT-SIGNATURE is not a valid x402 payment payload", []}
    end
  end

  defp failed(conn, requirements, reason, payer) do
    settlement = %{
      success: false,
      errorReason: reason,
      transaction: "",
      network: @network,
      payer: payer
    }

    required(conn, requirements, reason, [{"payment-response", encode(settlement)}])
  end

  defp hex?("0x" <> rest, length),
    do: byte_size(rest) == length and Regex.match?(~r/\A[0-9a-fA-F]+\z/, rest)

  defp hex?(_, _), do: false

  defp timestamp(value) when is_binary(value) and byte_size(value) <= 20, do: Integer.parse(value)
  defp timestamp(_), do: :error

  defp expose(conn),
    do:
      put_resp_header(conn, "access-control-expose-headers", "PAYMENT-REQUIRED, PAYMENT-RESPONSE")

  defp encode(map), do: map |> Jason.encode!() |> Base.encode64()
end
