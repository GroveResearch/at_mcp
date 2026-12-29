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

  # Two or more domain segments and a name, as the NSID syntax spells them.
  @nsid ~r/\A[a-zA-Z](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?(?:\.[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?)+\.[a-zA-Z][a-zA-Z0-9]{0,62}\z/

  # What the PDS forwards to: a DID and the service's id in its document. It
  # is sent as a header, so nothing else may be in it.
  @service ~r/\Adid:(?:plc:[a-z2-7]{24}|web:[a-zA-Z0-9.-]+(?:%3A[0-9]{1,5})?)#[a-zA-Z0-9_-]{1,64}\z/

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
        "the town's agent methods have tools of their own, such as get_principals and identity_status"

      "admin" in String.split(lower, ".") ->
        "at_mcp doesn't administer services"

      String.ends_with?(lower, ".actor.getpreferences") ->
        "use get_preferences"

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

  @doc "Refuses what this network's own AppView is known not to serve, before anything is sent."
  def served(method, service) do
    prefix = AtMcp.Network.namespace() <> "."

    if service == AtMcp.Network.appview_service() and String.starts_with?(method, prefix),
      do: AtMcp.Effects.served(String.replace_prefix(method, prefix, "")),
      else: :ok
  end

  defp invalid(field, message), do: {:error, {:invalid_argument, field, message}}
end
