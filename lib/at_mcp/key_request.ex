defmodule AtMcp.KeyRequest do
  @moduledoc """
  A new login key for an agent that lost its own (`at_mcp-accounts
  request-key NAME`, then `--resume`): the town PDS's
  `town.delve.agent.presentKey`, then a principal's `approveKey`.

  **The key** is a new P-256 key made on this installation, in the keys
  folder, and never leaves it. presentKey takes no session: the key's own
  proof is the credential (`loginKeyProof`, typ `agent-key-proof+jwt`:
  `iss` the did:key, `sub` the agent's DID, `aud` the PDS's DID, `lxm`
  `presentKey`, at most 5 minutes old and good once). The PDS holds the key
  for 24 hours (presenting it again refreshes it, up to 5 keys per agent
  at once); holding it changes nothing about the account.

  **The key code** the PDS answers is `key_code/2`: the first 16 base32
  characters (RFC 4648, 80 bits) of SHA-256 over `<agent DID>|<did:key>`,
  as `XXXX-XXXX-XXXX-XXXX`. The PDS's answer is taken only when it is that
  code for the key this machine made, so the code shown is bound to it.
  The operator gives it to a principal by another channel; the principal
  approves with it (the app, or `approve_key`). Anyone who knows the
  agent's DID can present a key: the code is what ties the approval to this
  one.

  **Approval** is learned by signing in with the new key: the PDS has no
  status query for a presented key. Until someone up the agent's chain
  approves it, the key doesn't sign in; after 24 hours it lapses, and
  presenting it again (the same command) holds it once more. Approval
  places and lifts no stop.

  Everything outside (the helper, HTTP) comes in through `deps`, so it is
  tested without a network.
  """

  alias AtMcp.Effects.Failure

  @base32 ~c"ABCDEFGHIJKLMNOPQRSTUVWXYZ234567"

  @doc """
  Presents the key at `key_file` (made first if it isn't there; kept from an
  earlier try if it is) for the agent `did` at `service`, with no session.

  Answers `%{did, login_key, key_code}`, or a `Failure` whose `detail` names
  the refusal and whose message says what would change it.

  `deps`: `:helper` (the Spaces helper's call), `:get_json` (a GET answering
  decoded JSON), and `:post_json` (an unauthenticated POST answering
  decoded JSON or `{:error, {:http, status, body}}`).
  """
  def present(service, did, key_file, deps) do
    base = base(service)
    post = Map.get(deps, :post_json, &AtMcp.Join.post_json/2)

    with {:ok, names} <- names(),
         method = names.agent <> ".presentKey",
         {:ok, did_key, proof} <- prepared(base, did, key_file, method, deps) do
      body = %{"agent" => did, "loginKey" => did_key, "loginKeyProof" => proof}
      code = key_code(did, did_key)

      case post.(base <> "/xrpc/" <> method, body) do
        {:ok, %{"keyCode" => said}} when is_binary(said) ->
          if normalize(said) == normalize(code),
            do: {:ok, %{did: did, login_key: did_key, key_code: code}},
            else: {:error, other_code()}

        {:ok, _} ->
          {:error, other_code()}

        {:error, reason} ->
          {:error, refusal(reason, key_file, deps[:name] || "NAME")}
      end
    end
  end

  # The PDS answered a code that isn't this key's: it can't be given to a
  # principal, since approving it would install some other key.
  defp other_code,
    do:
      Failure.new(:indeterminate,
        detail: :key_code_unreadable,
        message:
          "The PDS's answer wasn't the key code of the key made here, so no code is shown: a principal approving another code would install another key. Run the same command again; if it says this again, report it."
      )

  @doc """
  The key code of `did_key` for the agent `did`, as the PDS computes it
  (`recoveryKeyCode`): SHA-256 over `"<did>|<did_key>"`, its first 80 bits
  as 16 base32 characters (RFC 4648), in groups of four.
  """
  def key_code(did, did_key) do
    <<bits::bitstring-size(80), _::bitstring>> = :crypto.hash(:sha256, "#{did}|#{did_key}")

    for(<<c::5 <- bits>>, into: "", do: <<Enum.at(@base32, c)>>)
    |> String.graphemes()
    |> Enum.chunk_every(4)
    |> Enum.map_join("-", &Enum.join/1)
  end

  # As the PDS compares codes: case, spaces and dashes ignored.
  defp normalize(code), do: code |> String.upcase() |> String.replace(~r/[^A-Z0-9]/, "")

  @doc "The did:key of the key at `key_file`, read with the helper."
  def did_key(key_file, deps) do
    case deps.helper.("key.public", %{keyFile: key_file}) do
      {:ok, %{"didKey" => "did:key:" <> _ = did_key}} ->
        {:ok, did_key}

      {:error, _} = error ->
        error

      _ ->
        {:error,
         Failure.new(:indeterminate,
           message: "The Spaces helper's answer about the new key wasn't a key."
         )}
    end
  end

  # The PDS's DID, the key (made or kept) and its proof for `method`, with
  # sub the agent. Nothing is sent before all three are in hand.
  defp prepared(service, did, key_file, method, deps) do
    with {:ok, pds_did} <- pds_did(service, deps),
         {:ok, did_key} <- key(key_file, deps) do
      case deps.helper.("key.prove", %{
             keyFile: key_file,
             iss: did_key,
             sub: did,
             aud: pds_did,
             lxm: method
           }) do
        {:ok, %{"proof" => proof}} when is_binary(proof) ->
          {:ok, did_key, proof}

        {:error, _} = error ->
          error

        _ ->
          {:error,
           Failure.new(:indeterminate,
             message: "The Spaces helper's answer wasn't a proof; nothing was sent."
           )}
      end
    end
  end

  # The key presented: kept from an earlier try (presenting it again
  # refreshes it at the PDS), or made now.
  defp key(key_file, deps) do
    result =
      if File.exists?(key_file),
        do: deps.helper.("key.public", %{keyFile: key_file}),
        else: deps.helper.("key.generate", %{keyFile: key_file})

    case result do
      {:ok, %{"didKey" => "did:key:" <> _ = did_key}} ->
        {:ok, did_key}

      {:error, _} = error ->
        error

      _ ->
        {:error,
         Failure.new(:indeterminate,
           message: "The Spaces helper's answer wasn't a key; nothing was sent."
         )}
    end
  end

  defp pds_did(service, deps) do
    case deps.get_json.(base(service) <> "/xrpc/com.atproto.server.describeServer") do
      {:ok, %{"did" => "did:" <> _ = did}} ->
        {:ok, did}

      _ ->
        {:error,
         Failure.new(:indeterminate,
           detail: :unreadable_server,
           message: "The PDS didn't say its DID; nothing was sent."
         )}
    end
  end

  defp names do
    case AtMcp.Network.spaces() do
      %{agent: _} = names ->
        {:ok, names}

      _ ->
        {:error,
         Failure.new(:refused,
           detail: :key_requests_not_served,
           message:
             "Nothing was sent: a new key is presented to delve.town's own PDS, and at_mcp is on #{AtMcp.Network.label()}."
         )}
    end
  end

  defp base(service) do
    %URI{scheme: scheme, host: host, port: port} = URI.parse(service)
    "#{scheme}://#{host}" <> if(port in [nil, 80, 443], do: "", else: ":#{port}")
  end

  # presentKey's refusals, each with what would change it. None changed
  # anything at the PDS; a key presented by an earlier run stays held until
  # its 24 hours end, so the message doesn't say nothing is held.
  @unchanged "This run changed nothing at the PDS (a key presented earlier stays held until its 24 hours end): "

  defp refusal(reason, key_file, account) do
    f = to_failure(reason)
    name = if f.detail, do: f.detail |> to_string() |> Macro.camelize()

    case said(name, f.status, {key_file, account}) do
      nil when f.kind == :indeterminate ->
        %{
          f
          | detail: f.detail || :key_request_unknown,
            message:
              "It isn't known whether the PDS holds the key (#{f.message || "no answer"}). Run the same command again: it presents the same key, which is safe, and prints its key code."
        }

      nil ->
        f

      {code, message} ->
        %{f | kind: :refused, detail: code, message: @unchanged <> message}
    end
  end

  defp to_failure(%Failure{} = f), do: f

  defp to_failure({:http, status, %{} = body}),
    do:
      Failure.new(
        if(status in 400..499 and status not in [408, 429], do: :refused, else: :indeterminate),
        status: status,
        detail: body["error"],
        message: body["message"]
      )

  defp to_failure({:http, status}), do: to_failure({:http, status, %{}})
  defp to_failure(_), do: Failure.new(:indeterminate, message: nil)

  defp said("InvalidKeyProof", _, _),
    do:
      {:invalid_key_proof,
       "the PDS didn't accept the new key's proof. Run the same command again (a new proof is made); if it fails again, check this machine's clock."}

  defp said("KeyInUse", _, {key_file, account}),
    do:
      {:key_in_use,
       "the new key is enrolled on, held for or presented for another account. Don't delete it (#{key_file}): it may be that account's way in. Run at_mcp-accounts request-key #{account} --cancel, which moves it aside, then the same command again: a new one is made."}

  defp said("NotAnAgent", _, _),
    do:
      {:not_an_agent,
       "this account has no complete pair with a principal, so no one could approve a key for it. It names its principal first (name_principal), and the principal endorses it."}

  defp said("AccountNotFound", _, _),
    do:
      {:account_not_found,
       "this PDS doesn't host the agent. Check the agent's DID (--did) and its PDS (--service)."}

  defp said(name, status, _) when name in ["RateLimitExceeded"] or status == 429,
    do:
      {:key_request_rate_limited,
       "the PDS is limiting these requests from this address now. Try again later; the same key is used."}

  defp said(name, status, _)
       when name in ["MethodNotImplemented", "XrpcNotSupported"] or status in [404, 501],
       do:
         {:key_requests_not_served,
          "this PDS doesn't take presented keys yet (no presentKey). Try again once it does."}

  defp said(_, _, _), do: nil
end
