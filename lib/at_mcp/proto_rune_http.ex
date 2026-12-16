defmodule AtMcp.ProtoRuneHTTP do
  @moduledoc """
  proto_rune's HTTP adapter for AtMcp: proto_rune's Req adapter, with Req's
  own retries turned off for a request that carries a DPoP proof.

  Req retries a GET that answered 408, 429 or 5xx, and it sends the same
  headers again. A DPoP proof is good for one request (its `jti`), so the
  account's server refuses the repeat as a replayed proof, and a passing 502
  became a refused credential. A DPoP request is sent once; its failure is
  classified as it is (`AtMcp.Effects.ProtoRune`), and a refused token is
  recovered by a fresh session and one more request with a new proof, as
  `AtMcp.Effects` recovers any refused credential. Requests with a bearer
  token (app passwords, service auth) keep Req's retries.

  The `DPoP-Nonce` an answer to a DPoP request gives is kept for the next
  proof to that server (`AtMcp.DPoPNonces`), which proto_rune doesn't do.

  Delete the retry part when proto_rune builds a fresh proof per attempt,
  and the nonce part when it keeps nonces between calls.
  """

  @behaviour ProtoRune.HTTPClient.Adapter

  @impl true
  def request(method, url, opts) do
    if dpop?(opts) do
      result =
        ProtoRune.HTTPClient.Adapters.Req.request(method, url, Keyword.put(opts, :retry, false))

      keep_nonce(url, result)
      result
    else
      ProtoRune.HTTPClient.Adapters.Req.request(method, url, opts)
    end
  end

  defp keep_nonce(url, {:ok, %Req.Response{} = response}) do
    case Req.Response.get_header(response, "dpop-nonce") do
      [nonce | _] -> AtMcp.DPoPNonces.put(to_string(url), nonce)
      [] -> :ok
    end
  end

  defp keep_nonce(_url, _result), do: :ok

  defp dpop?(opts) do
    Enum.any?(Keyword.get(opts, :headers, []), fn {name, _} ->
      String.downcase(to_string(name)) == "dpop"
    end)
  end
end
