defmodule AtMcp.Actors do
  @moduledoc """
  Whether an account a tool names exists, said only as its resolver says it.

  A DID is checked for its form first, here, with nothing sent: the DID
  syntax every method shares (`AtMcp.WebLink.did?/1`), and for a `did:plc`
  its own, `did:plc:` and 24 characters of base32 (`a`–`z`, `2`–`7`). A well-formed DID is looked up at its
  directory (the PLC directory, `AT_MCP_PLC_URL`, or a `did:web`'s own
  host), and a handle with `com.atproto.identity.resolveHandle` at the
  account's PDS.

  Only the resolver saying so makes an account missing: the directory
  answering 404 for a DID (or DNS having no name for a did:web's host; a
  410 is a did:plc deactivated there, or a did:web whose site no longer
  serves its document), or the PDS answering 400 `HandleNotFound`
  for a handle, which is said as not resolving now: the PDS answers so too
  when the handle's own DNS or HTTPS fails. Anything else (a timeout, a 5xx, no
  answer) is "couldn't check", never "doesn't exist". A DID of another
  method can't be looked up here, and is said as couldn't check too.
  """

  alias AtMcp.Effects.Failure

  # Beyond the DID syntax every method shares (`AtMcp.WebLink.did?/1`), a
  # did:plc's identifier is 24 characters of base32.
  @plc ~r/\Adid:plc:[a-z2-7]{24}\z/

  @doc "`:ok` for a well-formed DID; otherwise an argument refusal, with nothing sent."
  def well_formed(did, field \\ "actor")

  def well_formed(did, field) when is_binary(did) do
    cond do
      not AtMcp.WebLink.did?(did) ->
        malformed(did, field, "a DID is did:, its method and its identifier")

      String.starts_with?(did, "did:plc:") and not Regex.match?(@plc, did) ->
        malformed(
          did,
          field,
          "a did:plc is did:plc: and 24 characters, the letters a to z and the digits 2 to 7"
        )

      true ->
        :ok
    end
  end

  defp malformed(did, field, form),
    do:
      {:error,
       Failure.new(:refused,
         detail: :invalid_argument,
         message: "#{field} #{did} isn't a well-formed DID: #{form}"
       )}

  @doc """
  Whether `actor`, a handle or DID, names an account: `:ok`, or a refusal
  that it doesn't (`:no_such_handle`, `:no_such_did`), or that it couldn't be
  checked (`:account_unchecked`).
  """
  def exists(_session, "did:" <> _ = did) do
    with :ok <- well_formed(did) do
      case did_document(did) do
        {:ok, _doc} -> :ok
        error -> error
      end
    end
  end

  def exists(session, handle) when is_binary(handle) do
    with {:ok, _did} <- resolve_handle(session, handle), do: :ok
  end

  @doc """
  The DID a handle resolves to at the account's PDS, or why not: no account
  has it (the PDS answered 400), or it couldn't be checked.
  """
  def resolve_handle(session, handle) do
    case AtMcp.ATProto.pds_get(session, "com.atproto.identity.resolveHandle", %{handle: handle}) do
      {:ok, %{did: "did:" <> _ = did}} -> {:ok, did}
      {:ok, %{"did" => "did:" <> _ = did}} -> {:ok, did}
      {:ok, _other} -> {:error, unchecked(handle, "its PDS answered without a DID")}
      {:error, reason} -> {:error, handle_failure(handle, reason)}
    end
  end

  @doc "A handle's resolution failure, as `resolve_handle/2` words it."
  def handle_failure(handle, reason) do
    cond do
      status(reason) == 400 and handle_not_found?(reason) -> no_such_handle(handle)
      true -> unchecked(handle, answered(status(reason)))
    end
  end

  # resolveHandle's own error for a handle no account has (its lexicon's
  # HandleNotFound): any other 400 isn't a no.
  defp handle_not_found?(%Failure{detail: detail}),
    do: detail in ["HandleNotFound", :handle_not_found]

  defp handle_not_found?(%{reason: reason}), do: reason in [:handle_not_found, "handle_not_found"]
  defp handle_not_found?(_reason), do: false

  @doc """
  A well-formed DID's document, from its directory, or why not: none is
  registered (404), a did:plc is deactivated (410) or a did:web's site no
  longer serves it (410), or it couldn't be read.
  """
  def did_document(did) do
    case directory_url(did) do
      nil ->
        {:error, unchecked(did, "at_mcp looks up only did:plc and did:web identities")}

      url ->
        case Req.get(url, redirect: false, retry: false, receive_timeout: 10_000) do
          {:ok, %{status: 200, body: %{} = doc}} ->
            {:ok, doc}

          {:ok, %{status: 200, body: body}} when is_binary(body) ->
            case Jason.decode(body) do
              {:ok, %{} = doc} -> {:ok, doc}
              _ -> {:error, unchecked(did, "its directory's answer wasn't a DID document")}
            end

          {:ok, %{status: 404}} ->
            {:error, no_such_did(did)}

          # A PLC tombstone: the DID was registered, and is deactivated. A
          # did:web's site answering 410 says only that it no longer serves
          # the document.
          {:ok, %{status: 410}} ->
            if String.starts_with?(did, "did:plc:"),
              do:
                {:error,
                 Failure.new(:refused,
                   detail: :did_deactivated,
                   message: "#{did} has been deactivated at its directory."
                 )},
              else:
                {:error,
                 Failure.new(:refused,
                   detail: :no_such_did,
                   message: "#{did}'s website no longer serves its DID document."
                 )}

          {:ok, %{status: status}} ->
            {:error, unchecked(did, answered(status))}

          # A did:web's host DNS has no name for: the resolver's own no. For
          # a did:plc it is the directory's own host that didn't resolve.
          {:error, %{reason: :nxdomain}} ->
            if String.starts_with?(did, "did:web:"),
              do: {:error, no_such_did(did)},
              else: {:error, unchecked(did, "its directory's address doesn't resolve")}

          {:error, _reason} ->
            {:error, unchecked(did, answered(nil))}
        end
    end
  end

  defp directory_url("did:plc:" <> _ = did),
    do:
      String.trim_trailing(Application.get_env(:at_mcp, :plc_url) || "https://plc.directory", "/") <>
        "/" <> did

  defp directory_url("did:web:" <> rest) do
    [host | path] = String.split(rest, ":")
    host = URI.decode(host)

    case path do
      [] -> "https://#{host}/.well-known/did.json"
      parts -> "https://#{host}/#{Enum.map_join(parts, "/", &URI.decode/1)}/did.json"
    end
  end

  defp directory_url(_did), do: nil

  @doc false
  def no_such_handle(handle),
    do:
      Failure.new(:refused,
        detail: :no_such_handle,
        message: "@#{handle} doesn't resolve to an account right now."
      )

  @doc false
  def no_such_did(did),
    do: Failure.new(:refused, detail: :no_such_did, message: "No DID #{did} is registered.")

  @doc false
  def unchecked(actor, why),
    do:
      Failure.new(:refused,
        detail: :account_unchecked,
        message: "Couldn't check whether #{actor} names an account: #{why}."
      )

  defp answered(nil), do: "its resolver didn't answer"
  defp answered(status), do: "its resolver answered #{status}"

  defp status(%Failure{status: status}), do: status
  defp status(%{http_status: status}), do: status
  defp status(_reason), do: nil
end
