defmodule AtMcp.QueryMethods do
  @moduledoc """
  What `xrpc_query` may ask, and of whom.

  A query is a GET, which no lexicon lets change anything, and a grant that
  may only read may call it. So the methods refused here are those whose
  answer is itself a power or a secret, or that a read grant was never
  understood to give:

    * `com.atproto.*` is closed but for the methods listed in `@protocol`.
      Its other queries hand out service tokens and Spaces credentials, list
      app passwords and invite codes, give the account's email address, serve
      whole repositories as files, or administer the server; a method added
      to the protocol later stays refused until someone has read it.
    * the town's agent routes (`AtMcp.Network.spaces/0`'s `agent`), which
      have tools of their own.
    * administration, in any namespace.
    * `chat.bsky.*`: private messages, which no at_mcp grant reads.
    * `actor.getPreferences`, which holds the account's birth date;
      `get_preferences` reads the rest.

  An NSID's authority compares without regard to case, so it is lower-cased
  before any of this is decided, and sent that way.
  """

  @protocol ~w(
    com.atproto.identity.resolveDid
    com.atproto.identity.resolveHandle
    com.atproto.identity.resolveIdentity
    com.atproto.label.queryLabels
    com.atproto.lexicon.resolveLexicon
    com.atproto.repo.describeRepo
    com.atproto.repo.getRecord
    com.atproto.repo.listRecords
    com.atproto.server.describeServer
    com.atproto.sync.getHostStatus
    com.atproto.sync.getLatestCommit
    com.atproto.sync.getRepoStatus
    com.atproto.sync.listBlobs
    com.atproto.sync.listHosts
    com.atproto.sync.listRepos
    com.atproto.sync.listReposByCollection
  )

  # A parameter of these names a host the server then asks, so it can carry
  # text to whoever runs that host.
  @lookups ~w(
    com.atproto.identity.resolveDid
    com.atproto.identity.resolveHandle
    com.atproto.identity.resolveIdentity
    com.atproto.lexicon.resolveLexicon
  )

  # Two or more domain segments and a name, as the NSID syntax spells them.
  @nsid ~r/\A[a-zA-Z](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?(?:\.[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?)+\.[a-zA-Z][a-zA-Z0-9]{0,62}\z/

  # What the PDS forwards to: a DID and the service's id in its document. It
  # is sent as a header, so nothing else may be in it.
  @service ~r/\Adid:(?:plc:[a-z2-7]{24}|web:[a-zA-Z0-9.-]+(?:%3A[0-9]{1,5})?)#[a-zA-Z0-9_-]{1,64}\z/

  # A query's parameters name what to read. Room for a page of addresses, not
  # for a document.
  @params_cap 4_000

  @doc "The method to ask, as it is sent, or why it is refused."
  def method(nsid) when is_binary(nsid) do
    if byte_size(nsid) <= 317 and Regex.match?(@nsid, nsid) do
      nsid = AtMcp.Effects.nsid_normal(nsid)

      case refused(nsid) do
        nil -> {:ok, nsid}
        why -> invalid("method", "can't be #{nsid}: #{why}")
      end
    else
      invalid("method", "must be a method's NSID, such as app.bsky.feed.getFeedSkeleton")
    end
  end

  defp refused(nsid) do
    # The name compares exactly, but a server that ignored its case would
    # answer the same: so does this.
    lower = String.downcase(nsid)

    cond do
      String.starts_with?(lower, "com.atproto.") ->
        if nsid not in @protocol,
          do:
            "of com.atproto, this tool asks only #{Enum.map_join(@protocol, ", ", &String.replace_prefix(&1, "com.atproto.", ""))}"

      String.starts_with?(lower, "chat.bsky.") ->
        "at_mcp doesn't read private messages"

      agent_route?(lower) ->
        "the town's agent methods aren't read this way: identity_status says whether this account may act"

      "admin" in String.split(lower, ".") ->
        "at_mcp doesn't administer services"

      # Ozone's reports, accounts and moderators.
      String.starts_with?(lower, "tools.ozone.") ->
        "at_mcp doesn't administer services"

      String.ends_with?(lower, ".actor.getpreferences") ->
        "it holds the account's private settings"

      # Matches found from a phone's address book.
      String.contains?(lower, ".contact.") ->
        "it holds private contacts"

      # Unfiltered, it shows group posts their moderators removed.
      String.ends_with?(lower, ".notification.listnotifications") ->
        "get_notifications reads them, without what groups have removed"

      true ->
        nil
    end
  end

  defp agent_route?(lower) do
    Enum.any?(AtMcp.Network.names(), fn network ->
      case AtMcp.Network.spaces_of(network) do
        %{agent: agent} -> String.starts_with?(lower, agent <> ".")
        nil -> false
      end
    end)
  end

  @doc "The parameters as `{name, text}` pairs in name order, an array's values repeating its name."
  def params(nil), do: {:ok, []}

  def params(%{} = params) do
    with {:ok, pairs} <- pairs(params) do
      if byte_size(URI.encode_query(pairs)) <= @params_cap,
        do: {:ok, pairs},
        else: invalid("params", "can't be longer than #{@params_cap} characters in all")
    end
  end

  defp pairs(params) do
    params
    |> Enum.map(fn {name, value} -> {to_string(name), value} end)
    |> Enum.sort()
    |> Enum.reduce_while({:ok, []}, fn {name, value}, {:ok, pairs} ->
      case texts(value) do
        {:ok, texts} -> {:cont, {:ok, pairs ++ Enum.map(texts, &{name, &1})}}
        :error -> {:halt, bad_param(name)}
      end
    end)
  end

  defp bad_param(name),
    do:
      invalid(
        "params",
        "#{name} must be text, a number, true or false, or a list of those: a query takes nothing nested"
      )

  defp texts(nil), do: {:ok, []}

  defp texts(values) when is_list(values) do
    if Enum.all?(values, &plain?/1), do: {:ok, Enum.map(values, &to_string/1)}, else: :error
  end

  defp texts(value), do: if(plain?(value), do: {:ok, [to_string(value)]}, else: :error)

  defp plain?(value),
    do: is_binary(value) or is_integer(value) or is_float(value) or is_boolean(value)

  @doc """
  Who is asked: `service` as given, else the AppView of the method's
  namespace, else the account's own server (nil) for `com.atproto`. Any
  other method runs on a service only the caller can name.
  """
  def service(_method, service) when is_binary(service) do
    if Regex.match?(@service, service),
      do: {:ok, service},
      else:
        invalid(
          "service",
          "must be a DID and the id of a service in its DID document, such as did:web:api.bsky.app#bsky_appview"
        )
  end

  def service("com.atproto." <> _, nil), do: {:ok, nil}

  def service(method, nil) do
    case AtMcp.Network.appview_for(method) do
      nil ->
        invalid(
          "service",
          "is needed for #{method}: name the service that runs it, as <DID>#<service id>"
        )

      service ->
        {:ok, service}
    end
  end

  @doc """
  Whether a grant of `scope` may have `service` asked. Its parameters are
  delivered to the service it names, with a token that says which account
  sent them. That is a way to send, so past the account's own server and the
  networks' AppViews it takes a grant that may write. A session without a
  scope (`at_mcp-stdio`) may do all.
  """
  def may_ask(scope, method, service) when scope in [:read, "read"] do
    cond do
      is_binary(service) and service not in AtMcp.Network.appviews() ->
        out_of_scope(
          "#{method} would send its parameters to #{service}, a service outside this account's networks"
        )

      AtMcp.Effects.nsid_normal(method) in @lookups ->
        out_of_scope(
          "#{method} looks up the host its parameter names, outside this account's networks"
        )

      true ->
        :ok
    end
  end

  def may_ask(_scope, _method, _service), do: :ok

  defp out_of_scope(why),
    do:
      {:error,
       AtMcp.Effects.Failure.new(:refused,
         detail: :out_of_scope,
         message:
           "Nothing was sent: this connection's grant only reads, and #{why}. The person who runs you can issue a grant with --scope write."
       )}

  @doc "Refuses what this network's own AppView is known not to serve, before anything is sent."
  def served(method, service) do
    prefix = AtMcp.Network.namespace() <> "."

    if service == AtMcp.Network.appview_service() and String.starts_with?(method, prefix),
      do: AtMcp.Effects.served(String.replace_prefix(method, prefix, "")),
      else: :ok
  end

  defp invalid(field, message), do: {:error, {:invalid_argument, field, message}}
end
