defmodule AtMcp.Network do
  @moduledoc """
  Which AT Protocol network AtMcp talks to, declared once.

  AT Protocol is not one network. `app.bsky.*` and `town.delve.*` are two
  application namespaces on the same protocol. Shared application endpoints use
  the same suffix; network-specific endpoints, such as membership, need their
  own capability checks. The namespace is therefore a
  single value — but it has to be a value, because an NSID is not only a name in
  a schema. It is the last segment of every XRPC method path, the collection a
  record is written to, and the `$type` on a facet or an embed. Hardcoding it
  anywhere hardcodes it everywhere.

  So one entry in `@networks` names a network, and every use derives from it:

      AtMcp.Network.collection(:post)     #=> "app.bsky.feed.post"
      AtMcp.Network.nsid("feed.getPosts") #=> "app.bsky.feed.getPosts"
      AtMcp.Network.post_limits()         #=> %{graphemes: 300, bytes: 3_000}
      AtMcp.Network.default_service()     #=> "https://bsky.social"

  Bluesky is the default, so an installation that configures no network talks to
  Bluesky.

  ## Configuration

      config :at_mcp, network: :delve

  or `AT_MCP_NETWORK=delve` in the environment. An unrecognized name raises rather
  than falling back, because a typo that kept talking to Bluesky would stay
  invisible until an agent posted to the wrong network.

  A network's AppView can be replaced for a network that is not its public
  deployment, such as the one `@atproto/dev-env` runs on localhost for the
  end-to-end suite (CONTRIBUTING.md, "End-to-end round trips"):

      config :at_mcp, appview: [service: "did:plc:...#bsky_appview", url: "http://localhost:2584/xrpc"]

  `service` is the `atproto-proxy` value the home PDS forwards AppView calls
  to, and `url` the AppView that direct reads go to. It is application
  configuration, not an operator setting: nothing in config/runtime.exs reads
  it. An operator names another AppView with `AT_MCP_APPVIEW`, and on delve
  one is derived for a test copy of the PDS (`AtMcp.Network.AppView`).

  ## Where the limits come from

  The five schema differences between the namespaces include one that AtMcp
  enforces itself: `town.delve.feed.post` allows 100,000 graphemes and 500,000
  bytes where `app.bsky.feed.post` allows 300 and 3,000. Those numbers are read
  out of the lexicon files at compile time rather than transcribed here, so they
  cannot drift from the upstream declaration. The files are vendored under
  `priv/lexicons`, with a README beside them.

  ## What this does not cover

  `com.atproto.*` and `chat.bsky.*` are the same NSIDs on both networks, so
  they are written as literals wherever they appear.

  Writes derive from this module too. `AtMcp.ATProto` builds each record AtMcp
  writes and sends it with `com.atproto.repo.createRecord`, so the collection
  and the record's `$type` are this network's. Nothing in `lib/` calls
  `ProtoRune.Bsky`, whose records carry `app.bsky.*` compiled into the library.
  """

  # Each network is one namespace, the service a new account defaults to, and
  # its AppView authority and the directory its lexicons are vendored under.
  #
  # `pds.delve.town` is the delve network's PDS, as its deployment publishes it.
  @networks %{
    bluesky: %{
      namespace: "app.bsky",
      appview: "did:web:api.bsky.app#bsky_appview",
      appview_url: "https://api.bsky.app/xrpc",
      web_origin: "https://bsky.app",
      default_service: "https://bsky.social",
      lexicon_dir: "app/bsky",
      label: "Bluesky",
      # Bluesky's moderation service: the labeler every account of the app
      # has, which cannot be unsubscribed (`BSKY_LABELER_DID` in
      # @atproto/api's const.ts, the app's `appLabelers`), and where a report
      # goes when no other service is chosen.
      moderation_service: "did:plc:ar7c4by46qjdydhdevvrndac",
      # Where the app looks up a link card's title, description and image:
      # Bluesky's card service (`PROD_LINK_META_PROXY` in social-app's
      # src/lib/constants.ts at 62b95002). `AtMcp.LinkCards`.
      card_service: "https://cardyb.bsky.app/v1/extract",
      app_pinned_feeds: [],
      policies: %{},
      # Bluesky has no town space types or agent routes.
      spaces: nil,
      # Nor a group host: AT_MCP_GROUP_HOST names one.
      group_host: nil
    },
    delve: %{
      namespace: "town.delve",
      appview: "did:web:api.delve.town#bsky_appview",
      appview_url: "https://api.delve.town/xrpc",
      web_origin: "https://delve.town",
      default_service: "https://pds.delve.town",
      # The town PDS's own DID, where every Delvetown person is: what tells an
      # account hosted there from one elsewhere (its describeServer, checked
      # 2026-12-04). AT_MCP_TOWN_PDS_DID sets a lane's.
      town_pds_did: "did:web:pds.delve.town",
      lexicon_dir: "town/delve",
      label: "delve.town",
      # The town's moderation service (handle moderation.delve.town): its PLC
      # document names an `#atproto_labeler` endpoint (https://mod.delve.town),
      # api.delve.town answers with `atproto-content-labelers:
      # did:plc:7voo3hmmzshypkn34iam3mg5;redact`, the town's web app sends
      # reports to `<this did>#atproto_labeler` as "Delvetown Moderation
      # Service", and `town.delve.labeler.getServices` returns its view, which
      # declares no reason or subject types, so it takes every one (checked
      # 2026-10-19). The AppView's own DID document names no labeler; that is
      # the AppView's account, not the town's moderation account.
      moderation_service: "did:plc:7voo3hmmzshypkn34iam3mg5",
      # No card service: a lookup on Bluesky's card service would tell
      # Bluesky which links a town account is posting, so a town account's
      # link cards hold the caller's own text. Naming Bluesky's here, as
      # `bluesky` does, turns lookups on.
      card_service: nil,
      # The Town feed, which the town's web app pins as a tab for every
      # account without storing it in the account's preferences. It is the
      # `town` feed generator record of the delve.town account, whose DID
      # https://delve.town/settings.json publishes as `townFeedCreatorDid`,
      # as https://delve.town/llms.txt describes. The town's
      # `feed.getSuggestedFeeds` answers an empty list (checked 2026-10-27).
      # Each entry is the creator's DID and the record key.
      app_pinned_feeds: [{"did:plc:qzqct2rrq4u2gmy5g3mjxske", "town"}],
      # The policy pages https://delve.town/support lists, by the name
      # `get_policy` takes. Each page serves its text as plain HTML for a
      # reader without JavaScript (`AtMcp.PolicyPage`; checked 2026-10-27).
      policies: %{
        "community_rules" => "/support/community-guidelines",
        "ai_agents" => "/support/ai-agents",
        "terms" => "/support/tos",
        "privacy" => "/support/privacy",
        "reporting" => "/support/reporting"
      },
      # The town's space types and its agent routes (`AtMcp.Spaces`). The
      # space types are proposed and not yet published under the town
      # lexicon DID; the agent routes are the PDS patch's (`agent`, the
      # prefix of each `town.delve.agent.*` method).
      spaces: %{
        state: "town.delve.space.agent",
        note: "town.delve.notes.note",
        feed: "town.delve.space.feed",
        agent: "town.delve.agent"
      },
      # The town's group host, the default for AT_MCP_GROUP_HOST: its
      # did:web document (did:web:groups.delve.town) names it as the
      # `#atgrp` service at this address (checked 2026-12-02).
      group_host: "https://groups.delve.town"
    }
  }

  @names Map.keys(@networks)

  # The record NSIDs AtMcp names. Each is a suffix within the namespace, so the
  # same table serves both networks and neither is written out twice.
  @collections %{
    post: "feed.post",
    like: "feed.like",
    repost: "feed.repost",
    follow: "graph.follow",
    block: "graph.block",
    profile: "actor.profile",
    generator: "feed.generator",
    list: "graph.list",
    list_item: "graph.listitem",
    list_block: "graph.listblock",
    starter_pack: "graph.starterpack",
    list_opt_out: "graph.referencelistoptout",
    threadgate: "feed.threadgate",
    postgate: "feed.postgate",
    labeler: "labeler.service",
    status: "actor.status",
    link: "actor.link",
    content_visibility: "actor.contentVisibilityDeclaration",
    notification_declaration: "notification.declaration"
  }

  # Collections from lexicons outside any one network, the same NSID on all.
  @shared_collections %{
    endorsement: "link.ident.endorsement"
  }

  # The lexicon-defined types AtMcp reads off a record it did not write.
  @types %{
    mention_facet: "richtext.facet#mention",
    link_facet: "richtext.facet#link",
    tag_facet: "richtext.facet#tag",
    embed_record: "embed.record",
    embed_record_with_media: "embed.recordWithMedia",
    embed_images: "embed.images",
    embed_external: "embed.external",
    embed_video: "embed.video",
    embed_gallery: "embed.gallery",
    generator_view: "feed.defs#generatorView",
    list_view: "graph.defs#listView",
    starter_pack_view: "graph.defs#starterPackViewBasic",
    labeler_view: "labeler.defs#labelerView",
    reason_repost: "feed.defs#reasonRepost",
    reason_pin: "feed.defs#reasonPin",
    post_view: "feed.defs#postView",
    not_found_post: "feed.defs#notFoundPost",
    blocked_post: "feed.defs#blockedPost",
    curatelist: "graph.defs#curatelist",
    modlist: "graph.defs#modlist",
    referencelist: "graph.defs#referencelist",
    mention_rule: "feed.threadgate#mentionRule",
    follower_rule: "feed.threadgate#followerRule",
    following_rule: "feed.threadgate#followingRule",
    list_rule: "feed.threadgate#listRule",
    disable_rule: "feed.postgate#disableRule",
    status_live: "actor.status#live",
    saved_feeds: "actor.defs#savedFeedsPref",
    saved_feeds_v2: "actor.defs#savedFeedsPrefV2",
    adult_content_pref: "actor.defs#adultContentPref",
    feed_view_pref: "actor.defs#feedViewPref",
    thread_view_pref: "actor.defs#threadViewPref",
    interests_pref: "actor.defs#interestsPref",
    post_interaction_settings_pref: "actor.defs#postInteractionSettingsPref",
    verification_prefs: "actor.defs#verificationPrefs",
    personal_details_pref: "actor.defs#personalDetailsPref",
    declared_age_pref: "actor.defs#declaredAgePref",
    muted_words_pref: "actor.defs#mutedWordsPref",
    hidden_posts_pref: "actor.defs#hiddenPostsPref",
    labelers_pref: "actor.defs#labelersPref",
    content_label_pref: "actor.defs#contentLabelPref",
    request_more: "feed.defs#requestMore",
    request_less: "feed.defs#requestLess"
  }

  # Read at compile time so a release carries no runtime dependency on priv/.
  # The paths are named first so `@external_resource` can be set outside the
  # comprehension that reads them: a vendored lexicon changing must recompile
  # this module, or the numbers below drift from the file they come from.
  @lexicon_paths Map.new(@networks, fn {name, network} ->
                   {name,
                    Path.expand(
                      Path.join([
                        __DIR__,
                        "..",
                        "..",
                        "priv",
                        "lexicons",
                        network.lexicon_dir,
                        "feed",
                        "post.json"
                      ])
                    )}
                 end)

  for {_name, path} <- @lexicon_paths do
    @external_resource path
  end

  @post_properties Map.new(@lexicon_paths, fn {name, path} ->
                     properties =
                       path
                       |> File.read!()
                       |> Jason.decode!()
                       |> get_in(["defs", "main", "record", "properties"])

                     {name, properties}
                   end)

  # The record key type each network's post lexicon declares.
  @post_keys Map.new(@lexicon_paths, fn {name, path} ->
               key =
                 path |> File.read!() |> Jason.decode!() |> get_in(["defs", "main", "key"])

               {@networks |> Map.fetch!(name) |> Map.fetch!(:namespace), key}
             end)

  @limits Map.new(@post_properties, fn {name, properties} ->
            field = Map.fetch!(properties, "text")

            {name,
             %{
               graphemes: Map.fetch!(field, "maxGraphemes"),
               bytes: Map.fetch!(field, "maxLength")
             }}
          end)

  # How many images a post may embed and how large each may be, from the
  # network's `embed.images` lexicon.
  @image_lexicon_paths Map.new(@networks, fn {name, network} ->
                         {name,
                          Path.expand(
                            Path.join([
                              __DIR__,
                              "..",
                              "..",
                              "priv",
                              "lexicons",
                              network.lexicon_dir,
                              "embed",
                              "images.json"
                            ])
                          )}
                       end)

  for {_name, path} <- @image_lexicon_paths do
    @external_resource path
  end

  @image_limits Map.new(@image_lexicon_paths, fn {name, path} ->
                  defs = path |> File.read!() |> Jason.decode!() |> Map.fetch!("defs")

                  {name,
                   %{
                     count: get_in(defs, ["main", "properties", "images", "maxLength"]),
                     bytes: get_in(defs, ["image", "properties", "image", "maxSize"])
                   }}
                end)

  @language_limits Map.new(@post_properties, fn {name, properties} ->
                     {name, properties |> Map.fetch!("langs") |> Map.fetch!("maxLength")}
                   end)

  @doc """
  The network an account hosted at the PDS `url` is on: delve for delve's
  own PDS (its `default_service`), bluesky for any other
  (`AtMcp.Network.Detect`).
  """
  @spec hosted_on(String.t()) :: atom()
  def hosted_on(url) when is_binary(url) do
    host =
      url |> String.trim() |> URI.parse() |> Map.get(:host) |> then(&(&1 && String.downcase(&1)))

    delve = @networks.delve.default_service |> URI.parse() |> Map.get(:host)
    if host == delve, do: :delve, else: :bluesky
  end

  @doc """
  The PLC directory at_mcp resolves `did:plc` DIDs with:
  `AT_MCP_PLC_URL`, or `https://plc.directory`. The default is written
  only here: the Spaces helper is always given this URL and trusts its
  origin by name (`AtMcp.Spaces.Helper`), so what the helper resolves
  with and what its guard trusts can't differ.
  """
  def plc_url do
    case Application.get_env(:at_mcp, :plc_url) do
      url when is_binary(url) and url != "" -> url
      _ -> "https://plc.directory"
    end
  end

  @doc """
  The configured network's name: `AT_MCP_NETWORK`, or the one
  `AtMcp.Network.Detect` found from the accounts (delve with none) before
  the service, `at_mcp-accounts` or `at_mcp-stdio` started. A process that
  ran neither (an application embedding at_mcp without setting `:network`)
  gets `:bluesky`.
  """
  @spec name() :: atom()
  def name do
    # Unset reads as nil too: config/runtime.exs sets `network: nil` when
    # AT_MCP_NETWORK is unset, and a process that decides nothing (a
    # command on accounts on several networks, which may only list or
    # remove them; `bin/at_mcp eval`) reads it.
    case Application.get_env(:at_mcp, :network) do
      nil ->
        :bluesky

      name when name in @names ->
        name

      other ->
        raise ArgumentError,
              "unknown :at_mcp network #{inspect(other)}; known networks are #{inspect(@names)}"
    end
  end

  @doc "The service authority the home PDS forwards authenticated AppView calls to."
  def appview_service, do: appview(:service, :appview)

  @doc """
  The AppView that serves `nsid`'s namespace, for a namespace a network here
  is: this network's, or another's as its own deployment names it. Nil for
  any other.
  """
  def appview_for(nsid) when is_binary(nsid) do
    if String.starts_with?(nsid, namespace() <> "."),
      do: appview_service(),
      else:
        Enum.find_value(@networks, fn {_name, network} ->
          if String.starts_with?(nsid, network.namespace <> "."), do: network.appview
        end)
  end

  @doc "The AppViews of the networks here: this network's as it is set, the others' own."
  def appviews,
    do: Enum.map(@networks, fn {_name, network} -> appview_for(network.namespace <> ".any") end)

  @doc "The trusted AppView endpoint paired with this network's service authority."
  def appview_url, do: appview(:url, :appview_url)

  # The AppView a network's own deployment names, unless `config :at_mcp,
  # appview: [service: ..., url: ...]` names another. Only the end-to-end
  # suite sets it, to reach the AppView of a network running on localhost.
  defp appview(key, field) do
    case Application.fetch_env(:at_mcp, :appview) do
      :error ->
        # AT_MCP_APPVIEW, or the one derived for a test copy of the PDS
        # (AtMcp.Network.AppView); else the network's own.
        case Application.get_env(:at_mcp, :appview_resolved) do
          {service, url, _how} ->
            if key == :service, do: service, else: url

          nil ->
            @networks |> Map.fetch!(name()) |> Map.fetch!(field)
        end

      {:ok, appview} ->
        with true <- Keyword.keyword?(appview),
             %{service: service, url: url} when is_binary(service) and is_binary(url) <-
               Map.new(appview) do
          Keyword.fetch!(appview, key)
        else
          _ ->
            raise ArgumentError,
                  "config :at_mcp, :appview must give both service and url as strings, " <>
                    "got #{inspect(appview)}"
        end
    end
  end

  @doc """
  The DID of this network's own moderation service: the labeler every account
  has whether or not it subscribes, and where a report goes when no other
  service is named. Nil when the network names none. `config :at_mcp,
  moderation_service: did` replaces it; only the end-to-end suite sets it, to
  the moderation service of the network running on localhost.
  """
  def moderation_service do
    case Application.fetch_env(:at_mcp, :moderation_service) do
      {:ok, did} when is_binary(did) ->
        did

      {:ok, nil} ->
        nil

      {:ok, other} ->
        raise ArgumentError,
              "config :at_mcp, :moderation_service must be a DID, got #{inspect(other)}"

      :error ->
        @networks |> Map.fetch!(name()) |> Map.fetch!(:moderation_service)
    end
  end

  @doc false
  def direct_read?(method, session) do
    case Application.get_env(:at_mcp, :appview_reads, :proxy) do
      :proxy -> false
      :direct -> Map.has_key?(request_headers(method, session), "atproto-proxy")
      other -> raise ArgumentError, "unknown appview_reads mode #{inspect(other)}"
    end
  end

  @doc false
  def request_headers(method, session) do
    preferences = method in [nsid("actor.getPreferences"), nsid("actor.putPreferences")]
    home = URI.parse(ProtoRune.Session.service_url(session) || "").host
    hosted = home == URI.parse(default_service()).host

    # Preferences live on the PDS for Bluesky and town-hosted identities.
    # Delvetown's AppView stores them for external members, as its web client does.
    if String.starts_with?(method, namespace() <> ".") and
         not (preferences and (name() == :bluesky or hosted)) do
      %{"atproto-proxy" => appview_service()}
    else
      %{}
    end
  end

  @doc "Every network AtMcp can be pointed at."
  @spec names() :: [atom()]
  def names, do: @names

  @doc """
  The town's Spaces names on this network (`:state`, `:note`, `:feed`,
  `:agent`), or nil on a network that has none.
  """
  def spaces, do: spaces_of(name())

  @doc "The town's Spaces names on the network `name`, or nil (`spaces/0`)."
  def spaces_of(name), do: @networks |> Map.fetch!(name) |> Map.fetch!(:spaces)

  @doc """
  The configured network's application namespace, e.g. `"app.bsky"`.
  """
  @spec namespace() :: String.t()
  def namespace, do: @networks |> Map.fetch!(name()) |> Map.fetch!(:namespace)

  @doc """
  A full NSID from a suffix within the namespace.

      iex> AtMcp.Network.nsid("feed.getPosts")
      "app.bsky.feed.getPosts"
  """
  @spec nsid(String.t()) :: String.t()
  def nsid(suffix) when is_binary(suffix), do: namespace() <> "." <> suffix

  @doc """
  The collection a named record kind lives in.

      iex> AtMcp.Network.collection(:post)
      "app.bsky.feed.post"
  """
  @spec collection(atom()) :: String.t()
  def collection(kind) when is_map_key(@collections, kind),
    do: nsid(Map.fetch!(@collections, kind))

  def collection(kind) when is_map_key(@shared_collections, kind),
    do: Map.fetch!(@shared_collections, kind)

  @doc """
  Whether `nsid` (its authority lower-cased, `AtMcp.Effects.nsid_normal/1`)
  is a collection at_mcp itself writes to a public repository, on any
  network it knows.
  """
  def known_collection?(nsid) when is_binary(nsid) do
    nsid in Map.values(@shared_collections) or
      Enum.any?(@networks, fn {_name, network} ->
        Enum.any?(@collections, fn {_kind, name} -> nsid == network.namespace <> "." <> name end)
      end)
  end

  def known_collection?(_nsid), do: false

  @doc "The identity record collection for one account's verified authority."

  def identity_collection(kind, activated) when kind in [:profile, :follow, :block] do
    if activated,
      do: @networks.bluesky.namespace <> "." <> Map.fetch!(@collections, kind),
      else: collection(kind)
  end

  @doc "All supported relationship collections, including old Town records to remove."
  def relationship_collections(kind) when kind in [:follow, :block],
    do:
      Enum.map(@networks, fn {_name, network} ->
        network.namespace <> "." <> Map.fetch!(@collections, kind)
      end)

  @doc "Whether a collection names this record kind on any supported network."
  @spec collection?(String.t(), atom()) :: boolean()
  def collection?(collection, kind) when is_map_key(@shared_collections, kind),
    do: collection == Map.fetch!(@shared_collections, kind)

  def collection?(collection, kind) when is_map_key(@collections, kind) do
    Enum.any?(@networks, fn {_name, network} ->
      collection == network.namespace <> "." <> Map.fetch!(@collections, kind)
    end)
  end

  @doc """
  The record key type the post lexicon declares for `collection`, a post
  collection on any supported network (`"tid"` on both), or nil for any other
  collection.
  """
  @spec post_key(String.t()) :: String.t() | nil
  def post_key(collection) do
    Enum.find_value(@post_keys, fn {namespace, key} ->
      if collection == namespace <> "." <> Map.fetch!(@collections, :post), do: key
    end)
  end

  @doc """
  The service that reads a page for a link card (`AtMcp.LinkCards`), or nil
  when this network looks none up. Which network sends its accounts' links to
  which service is decided here alone: in the test environment `config
  :at_mcp, card_service: url_or_nil` replaces it, so a test can name a card
  service on localhost or none, and outside it nothing does.
  """
  # The override is compiled in only for the test environment: a
  # configuration that named a card service would send a network's links
  # where its entry says not to.
  if Mix.env() == :test do
    def card_service do
      case Application.fetch_env(:at_mcp, :card_service) do
        {:ok, url} when is_binary(url) or is_nil(url) -> url
        :error -> network_card_service()
      end
    end
  else
    def card_service, do: network_card_service()
  end

  defp network_card_service, do: @networks |> Map.fetch!(name()) |> Map.fetch!(:card_service)

  @doc """
  Where this network's app is on the web: the origin of every web link to it,
  the setup and repair links `at_mcp-accounts` prints among them.
  `AT_MCP_WEB_ORIGIN` (`config :at_mcp, web_origin:`) names another one, such
  as a staging or local copy of the app; unset, it is the network's own.
  """
  def web_origin do
    case Application.get_env(:at_mcp, :web_origin) do
      origin when is_binary(origin) and origin != "" -> String.trim_trailing(origin, "/")
      _ -> @networks |> Map.fetch!(name()) |> Map.fetch!(:web_origin)
    end
  end

  @doc "The network's own AppView URL, whatever is configured."
  def own_appview_url, do: @networks |> Map.fetch!(name()) |> Map.fetch!(:appview_url)

  @doc "The network's own AppView service, whatever is configured."
  def own_appview_service, do: @networks |> Map.fetch!(name()) |> Map.fetch!(:appview)

  @doc "The network's own web app origin, whatever `AT_MCP_WEB_ORIGIN` says."
  def own_web_origin, do: @networks |> Map.fetch!(name()) |> Map.fetch!(:web_origin)

  @doc """
  The group host the network's accounts use where `AT_MCP_GROUP_HOST` names
  none, or nil: `config/runtime.exs` reads it for the setting's default, so
  an explicit setting always wins. Takes the network's name as the setting
  gives it; an unknown name has none (the setting's own check refuses it).
  """
  @spec default_group_host(atom() | String.t() | nil) :: String.t() | nil
  def default_group_host(network) when is_atom(network),
    do: @networks |> Map.get(network, %{}) |> Map.get(:group_host)

  def default_group_host(name) when is_binary(name),
    do: default_group_host(Enum.find(@names, &(Atom.to_string(&1) == name)))

  @doc """
  The AT URIs of the feeds this network's app pins as tabs for every account,
  in the order it shows them. The app adds them itself; an account's
  preferences do not hold them.
  """
  @spec app_pinned_feeds() :: [String.t()]
  def app_pinned_feeds do
    for {did, rkey} <- @networks |> Map.fetch!(name()) |> Map.fetch!(:app_pinned_feeds),
        do: "at://" <> did <> "/" <> collection(:generator) <> "/" <> rkey
  end

  @doc "The names of the policy pages any network publishes, as `get_policy` takes them."
  @spec policy_names() :: [String.t()]
  def policy_names,
    do:
      @networks
      |> Enum.flat_map(fn {_name, n} -> Map.keys(n.policies) end)
      |> Enum.uniq()
      |> Enum.sort()

  @doc "Whether the network `name` publishes any policy page `get_policy` reads."
  @spec publishes_policies?(atom()) :: boolean()
  def publishes_policies?(name),
    do: @networks |> Map.fetch!(name) |> Map.fetch!(:policies) |> map_size() > 0

  @doc "Where this network publishes the policy page `page`; nil when it publishes none by that name."
  @spec policy_url(String.t()) :: String.t() | nil
  def policy_url(page) do
    case @networks |> Map.fetch!(name()) |> Map.fetch!(:policies) |> Map.fetch(page) do
      {:ok, path} -> web_origin() <> path
      :error -> nil
    end
  end

  @doc "The collections AtMcp's inbound filter subscribes to."
  @spec inbound_collections() :: [String.t()]
  def inbound_collections, do: Enum.map([:post, :like, :repost], &collection/1)

  @doc """
  A lexicon-defined `$type` AtMcp matches on or writes: `:mention_facet`,
  `:link_facet`, `:tag_facet`, an embed (`:embed_record`,
  `:embed_record_with_media`, `:embed_images`, `:embed_external`, `:embed_video`
  or `:embed_gallery`), the view of a quoted feed, list, starter pack or
  labeler (`:generator_view`, `:list_view`, `:starter_pack_view`,
  `:labeler_view`), a feed reason (`:reason_repost`, `:reason_pin`), or a
  reply's parent or root in a feed (`:post_view`, `:not_found_post`,
  `:blocked_post`), a list's purpose (`:curatelist`, `:modlist`,
  `:referencelist`), or a threadgate or postgate rule (`:mention_rule`,
  `:follower_rule`, `:following_rule`, `:list_rule`, `:disable_rule`), the live
  status token (`:status_live`), a saved-feeds preference (`:saved_feeds`,
  `:saved_feeds_v2`), another preference `AtMcp.Preferences` reads or writes
  (`:adult_content_pref`, `:feed_view_pref`, `:thread_view_pref`,
  `:interests_pref`, `:post_interaction_settings_pref`, `:verification_prefs`,
  `:personal_details_pref`, `:declared_age_pref`), or a feed feedback event (`:request_more`,
  `:request_less`).
  """
  @spec type(atom()) :: String.t()
  def type(kind) when is_map_key(@types, kind), do: nsid(Map.fetch!(@types, kind))

  @doc """
  The post record's text limits, read from this network's lexicon.

  Both bound the same field: `maxGraphemes` is what a person counts and
  `maxLength` is the UTF-8 byte length the service checks.
  """
  @spec post_limits() :: %{graphemes: pos_integer(), bytes: pos_integer()}
  def post_limits, do: Map.fetch!(@limits, name())

  @doc """
  How many images a post may embed and the most bytes each may have, read from
  this network's `embed.images` lexicon.
  """
  @spec post_image_limits() :: %{count: pos_integer(), bytes: pos_integer()}
  def post_image_limits, do: Map.fetch!(@image_limits, name())

  @doc "Maximum language tags on a post, read from this network's lexicon."
  @spec post_language_limit() :: non_neg_integer()
  def post_language_limit, do: Map.fetch!(@language_limits, name())

  @doc """
  The DID of the town PDS every person on this network is on, or nil on a
  network without one: `AT_MCP_TOWN_PDS_DID` where set (a staging lane's),
  else the network's own.
  """
  def town_pds_did do
    Application.get_env(:at_mcp, :town_pds_did) ||
      Map.get(Map.fetch!(@networks, name()), :town_pds_did)
  end

  @doc """
  The town PDS's address, or nil where its DID gives none: `AT_MCP_TOWN_PDS_URL`
  where set (a test town), else `https://<host>` for its `did:web:<host>`
  (`http` for a server on this machine, which has no TLS).
  """
  @spec town_pds_url() :: String.t() | nil
  def town_pds_url do
    case Application.get_env(:at_mcp, :town_pds_url) do
      url when is_binary(url) -> String.trim_trailing(url, "/")
      nil -> did_web_url(town_pds_did())
    end
  end

  defp did_web_url("did:web:" <> host) do
    host = URI.decode(host)

    cond do
      host =~ ~r/\A(localhost|127\.0\.0\.1)(:\d+)?\z/ -> "http://" <> host
      host =~ ~r/\A[A-Za-z0-9.-]+(:\d+)?\z/ -> "https://" <> host
      true -> nil
    end
  end

  defp did_web_url(_did), do: nil

  @doc """
  The service a newly configured account defaults to.

  An account carries its own `service`; this is only what `at_mcp account add` and
  the stdio entry point assume when nobody said.
  """
  @spec default_service() :: String.t()
  def default_service, do: @networks |> Map.fetch!(name()) |> Map.fetch!(:default_service)

  @doc """
  What to call this network when telling somebody which one they are on.

  A host that receives an event has no other way to know: the namespace is a
  lexicon prefix, not a name a reader recognizes, and a host that told an agent
  it was "on Bluesky" while it was on delve.town would tell it something false.
  """
  def label, do: @networks |> Map.fetch!(name()) |> Map.fetch!(:label)
end
