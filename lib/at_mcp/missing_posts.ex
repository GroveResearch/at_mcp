defmodule AtMcp.MissingPosts do
  @moduledoc """
  Why the service shows nothing at a post's address (#677).

  An AppView answers the same for a post deleted, never written, or written
  and not (or not yet) indexed, and `getPosts` leaves the address out
  altogether. Each calls for something else from the reader, so for a post
  asked for by its address and not shown, at_mcp asks the one server that
  knows: the author's own, whose repository either holds the record or
  doesn't. The AppView's copy of a record isn't asked: it lags as its posts
  do, and would call a new post absent.

  Each missing post becomes `%{uri, why, written_at}`:

    * `not_indexed_yet`: in the repository, and its key's time is within the
      last #{10} minutes;
    * `no_created_at`: in the repository without the `createdAt` its lexicon
      requires, which the AppView never shows;
    * `not_shown`: in the repository; the service doesn't say why it doesn't
      show it (a takedown, a block, an indexing fault);
    * `not_in_repository`: deleted, or never written. A repository keeps no
      trace that would tell the two apart;
    * `other_network`: a record of another type than this network's posts,
      which its service never shows as one. Nothing is asked;
    * `unchecked`: the author's server couldn't be asked, or its answer
      couldn't be read.

  Another account's server is an address its DID document names, so it is
  asked through `AtMcp.Spaces.Guard`, with no credential; the account's own
  server is asked as the account.
  """

  alias AtMcp.ATProto
  alias AtMcp.Spaces.Guard

  @recent_ms 10 * 60 * 1000
  # A key's time is its author's clock, which may run ahead of this one.
  @ahead_ms 5 * 60 * 1000
  @timeout 6_000

  @whys ~w(not_indexed_yet no_created_at not_shown not_in_repository other_network unchecked)

  @doc "Every value `why` takes."
  def whys, do: @whys

  @doc """
  One entry for each of `uris`, in their order. `look` answers
  `{:ok, record}`, `{:ok, nil}` for a repository without it, or an error.
  All are asked at once and none for more than #{div(@timeout, 1000)} seconds.
  """
  def explain(uris, look) when is_function(look, 1) do
    uris
    |> Task.async_stream(&asked(&1, look),
      max_concurrency: AtMcp.Effects.max_batch(),
      timeout: @timeout,
      on_timeout: :kill_task,
      ordered: true
    )
    |> Enum.zip(uris)
    |> Enum.map(fn {answer, uri} ->
      written = written_at(uri)

      %{
        uri: uri,
        why: why(answer, written),
        written_at: written && DateTime.to_iso8601(written)
      }
    end)
  end

  # An answer the client library can't take (an error page, a name that isn't
  # text) is one post unchecked, never the end of the whole read.
  defp asked(uri, look) do
    if post?(uri), do: look.(uri), else: :other_network
  rescue
    error -> {:error, error}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  defp post?(uri) do
    case ATProto.parse_uri(uri) do
      {:ok, {_repo, collection, _rkey}} -> collection == AtMcp.Network.collection(:post)
      _ -> true
    end
  end

  defp why({:ok, :other_network}, _written), do: "other_network"
  defp why({:ok, {:ok, nil}}, _written), do: "not_in_repository"

  defp why({:ok, {:ok, %{} = record}}, written) do
    cond do
      not is_binary(record["createdAt"]) -> "no_created_at"
      recent?(written) -> "not_indexed_yet"
      true -> "not_shown"
    end
  end

  defp why(_answer, _written), do: "unchecked"

  defp recent?(nil), do: false

  defp recent?(written),
    do: DateTime.diff(DateTime.utc_now(), written, :millisecond) in -@ahead_ms..@recent_ms

  @tid_alphabet "234567abcdefghijklmnopqrstuvwxyz"

  @doc "When a post's key says it was written, or nil. The author's client chose the key."
  def written_at(uri) do
    import Bitwise

    with {:ok, {_repo, _collection, rkey}} <- ATProto.parse_uri(uri),
         true <- is_binary(rkey) and ATProto.tid?(rkey) do
      value =
        for <<char <- rkey>>, reduce: 0 do
          acc ->
            {at, 1} = :binary.match(@tid_alphabet, <<char>>)
            acc <<< 5 ||| at
        end

      case DateTime.from_unix(value >>> 10, :microsecond) do
        {:ok, time} -> DateTime.truncate(time, :second)
        _ -> nil
      end
    else
      _ -> nil
    end
  end

  @doc "The record at `uri` in its author's repository, asked of the server that holds it."
  def look(session, uri) do
    with {:ok, {repo, collection, rkey}} <- ATProto.parse_uri(uri) do
      params = %{repo: repo, collection: collection, rkey: rkey}

      if AtMcp.Interactions.own_repo?(session, repo) do
        session |> ATProto.get_record_as_stored(params) |> own_answer()
      else
        with {:ok, did} <- did(session, repo),
             {:ok, doc} <- AtMcp.Actors.did_document(did),
             # Its origin alone: a path or query in the DID document would
             # let its author choose what is asked, at any host.
             pds when is_binary(pds) <- origin(AtMcp.Network.Detect.pds_of(doc)) do
          [
            method: :get,
            url: pds <> "/xrpc/com.atproto.repo.getRecord",
            params: %{params | repo: did}
          ]
          |> Guard.request(cap: Guard.cap(:listing), trusted: own_server?(session, pds))
          |> answer()
        else
          nil -> {:error, :no_pds}
          error -> error
        end
      end
    end
  end

  # atproto's did:web is a host and no path. One with a path would let the
  # address itself carry text to that host.
  defp did(_session, "did:web:" <> host = did),
    do: if(String.contains?(host, ":"), do: {:error, :not_an_account}, else: {:ok, did})

  defp did(_session, "did:" <> _ = did), do: {:ok, did}
  defp did(session, handle), do: AtMcp.Actors.resolve_handle(session, handle)

  defp origin(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host, port: port}
      when scheme in ["https", "http"] and is_binary(host) and host != "" ->
        URI.to_string(%URI{scheme: scheme, host: host, port: port})

      _ ->
        nil
    end
  end

  defp origin(_none), do: nil

  # The account's own server is one its operator chose, as the Spaces helper
  # treats it (#473).
  defp own_server?(session, pds),
    do: Guard.origin(pds) == Guard.origin(ATProto.base_url(session))

  defp own_answer({:ok, %{"value" => %{} = record}}), do: {:ok, record}

  defp own_answer({:error, %ProtoRune.XRPC.Error{} = error}) do
    if error.reason in [:record_not_found, "record_not_found"],
      do: {:ok, nil},
      else: {:error, error}
  end

  defp own_answer(other), do: {:error, other}

  defp answer({:ok, %{status: 200, body: %{"value" => %{} = record}}}), do: {:ok, record}

  defp answer({:ok, %{status: 400, body: %{"error" => "RecordNotFound"}}}), do: {:ok, nil}

  defp answer(other), do: {:error, other}
end
