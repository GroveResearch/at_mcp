defmodule AtMcp.Summary do
  @moduledoc """
  The record shapes AtMcp reads out of application responses, declared once.

  Each field names the key an agent receives, the JSON type it receives, the
  response paths to read it from, and what it means. `extract/2` builds the
  summary `AtMcp.Effects.ProtoRune` returns; `properties/1` builds the JSON
  Schema `AtMcp.MCP.Schemas` declares. Both come from one list, so a tool cannot
  describe a field it does not return, or return one it does not describe.

  Paths are tried in order and the first value of the declared type wins, which
  is how one declaration covers responses that arrive with atom keys, snake_case
  string keys or camelCase string keys. A value of another type reads as absent
  rather than as a result that contradicts the declared schema.

  A field's type is `:string`, `:integer`, `:boolean`, `{:object, fields}` or
  `{:list, fields}` — declared the same way, one level down, so a nested shape
  is not a second mechanism. `{:list, fields, :omit_null}` is a list whose
  entries leave out the keys the response did not carry, `{:list, :string}` a
  list of strings, and `{:viewer, relationships}` a nested viewer read by the
  same rules as a shape's own `viewer` (a quoted post's author's, say).
  `{:shape, name}` is a whole shape declared here, extracted as `extract/2`
  extracts it: a post a notification group names, say.
  `{:web, :profile}` and `{:web, :record}` are a web link built by
  `AtMcp.WebLink` from the strings at its paths, in order: an account's handle
  and DID, or a record's AT URI and its author's handle.

  A shape's `viewer` relationships are read from the response's `viewer`, or
  from its `viewer_path` where the view nests them: a list member's are on the
  account, a starter pack's on its list.

  Write and action results are built from what the caller supplied rather than
  read out of a response, so they are not declared here.
  """

  @link_doc "Web link a person opens and shares in the app; the AT URI stays what tools take"

  # What an AppView returns for an image on a post it hydrated. These are URLs
  # it already hosts, not blobs to fetch: reading them is surfacing what the
  # response already carried.
  @image_view [
    {:alt, :string, [["alt"]],
     "The image's alt text; an empty string when the author wrote none"},
    {:thumb, :string, [["thumb"]], "URL of the AppView's thumbnail of the image"},
    {:fullsize, :string, [["fullsize"]], "URL of the AppView's full-size copy of the image"},
    {:blob_cid, :string, [["blob_cid"]], "Raw image blob CID when provided"},
    {:mime_type, :string, [["mime_type"]], "Raw image MIME type when provided"},
    {:size, :integer, [["size"]], "Raw image byte count when provided"},
    {:availability, :string, [["availability"]],
     "available URLs or unhydrated raw image reference"}
  ]

  @facets (for {key, doc} <- [
                 type: "link, mention or tag",
                 text: "Authored span",
                 uri: "Full link destination",
                 did: "Mentioned DID",
                 tag: "Hashtag"
               ] do
             {key, :string, [[Atom.to_string(key)]], doc}
           end)

  # An account as `actor.defs#profileViewBasic` names it.
  @account_basic [
    {:did, :string, [["did"]], "Account DID"},
    {:handle, :string, [["handle"]], "Account handle"},
    {:web_url, {:web, :profile}, [["handle"], ["did"]], @link_doc},
    {:display_name, :string, [["display_name"], ["displayName"]], "Display name"}
  ]

  # A link card as the AppView hydrated it, or as a raw record wrote it. A
  # card for a standard.site article or publication carries more, which the
  # app shows on it: the publication, its author, the publish date and the
  # reading time (`AtMcp.Post`).
  @link [
    {:uri, :string, [["uri"]], "The link's destination"},
    {:title, :string, [["title"]], "The card's title"},
    {:description, :string, [["description"]], "The card's description"},
    {:thumb, :string, [["thumb"]], "URL of the AppView's copy of the card's image"},
    {:published_at, :string, [["published_at"]],
     "When the linked page was published, as an ISO 8601 timestamp, when the service knows"},
    {:reading_time, :integer, [["reading_time"]],
     "How many minutes the linked article takes to read, when the service knows"},
    {:publication,
     {:object,
      [
        {:uri, :string, [["uri"]], "The publication's web address"},
        {:title, :string, [["title"]], "The publication's name"},
        {:description, :string, [["description"]], "The publication's description"}
      ]}, [["publication"]],
     "The publication the linked page belongs to, such as a standard.site blog; null when none"},
    {:author, {:object, @account_basic}, [["author"]],
     "The account the app names on the card as 'by @handle': the owner of the standard.site record behind it; null when none"},
    {:records, {:list, :string}, [["records"]],
     "AT URIs of the records behind the card, such as a site.standard.document; null when none"}
  ]

  @video [
    {:alt, :string, [["alt"]], "The video's alt text; null or empty when the author wrote none"},
    {:thumbnail, :string, [["thumbnail"]], "URL of the AppView's thumbnail of the video"},
    {:playlist, :string, [["playlist"]], "URL of the AppView's HLS playlist for the video"}
  ]

  # A label as the AppView returns it on a post or an account: what it says and
  # who applied it. A label an account applied to itself has its own DID as src.
  # A key the service did not send is left out of the label rather than sent as
  # null: most labels carry neither `neg` nor `exp`.
  @label [
    {:val, :string, [["val"]], "The label's value, such as bot or porn"},
    {:src, :string, [["src"]], "DID of the account or labeler that applied it"},
    {:neg, :boolean, [["neg"]], "True when this label removes an earlier one"},
    {:exp, :string, [["exp"]], "When the label expires, as an ISO 8601 timestamp"},
    {:uri, :string, [["uri"]],
     "What the label is on: the post, or for an account its DID or, for a label on its profile record, that record's AT URI"}
  ]

  # The viewing account's relationship, read from a response's `viewer`. Each
  # entry names the key an agent receives, what kind of value it is, the keys
  # the service may send it under, and what it means. A `:record` is the AT URI
  # of the account's own record (the uri an undo tool takes), a `:list` is the
  # AT URI of the list a relationship comes through, and a `:boolean` is a state
  # the service reports that has no record of this account's behind it.
  @post_viewer [
    {:like, :record, ["like"], "The viewing account's like record AT URI"},
    {:repost, :record, ["repost"], "The viewing account's repost record AT URI"},
    {:reply_disabled, :boolean, ["replyDisabled", "reply_disabled"],
     "True when the service says the viewing account cannot reply to this post"},
    {:embedding_disabled, :boolean, ["embeddingDisabled", "embedding_disabled"],
     "True when the service says the viewing account cannot quote this post"},
    {:thread_muted, :boolean, ["threadMuted", "thread_muted"],
     "True when the viewing account has muted this post's thread"},
    {:bookmarked, :boolean, ["bookmarked"],
     "True when the viewing account has bookmarked this post; unbookmark removes it"},
    {:pinned, :boolean, ["pinned"],
     "True when this is the post the viewing account pinned to its profile; unpin_post removes it"}
  ]

  @actor_viewer [
    {:following, :record, ["following"], "The viewing account's follow record AT URI"},
    {:followed_by, :record, ["followedBy", "followed_by"],
     "AT URI of their follow record for the viewing account"},
    {:blocking, :record, ["blocking"], "The viewing account's block record AT URI"},
    {:blocking_by_list, :list, ["blockingByList", "blocking_by_list"],
     "AT URI of the moderation list through which the viewing account blocks them"},
    {:blocked_by, :boolean, ["blockedBy", "blocked_by"],
     "True when they block the viewing account"},
    {:muted, :boolean, ["muted"], "True when the viewing account has muted them"},
    {:muted_by_list, :list, ["mutedByList", "muted_by_list"],
     "AT URI of the moderation list through which the viewing account mutes them"},
    {:muted_reposts, :boolean, ["mutedOnlyReposts", "muted_only_reposts"],
     "True when the viewing account hides only their reposts, the app's 'Reposts Hidden'"},
    {:muted_quotes, :boolean, ["mutedOnlyQuoteposts", "muted_only_quoteposts"],
     "True when the viewing account hides only their quote posts"}
  ]

  # What the app shows beside an account's name wherever it appears: the
  # verification check, and the Live badge (`actor.defs#verificationState`,
  # `#statusView`). Declared once for a profile, a post's author, a quoted
  # post's author and a notification's author.
  @verification [
    {:status, :string, [["verified_status"], ["verifiedStatus"]],
     "valid, invalid or none: valid is the check the app shows beside the name"},
    {:trusted_verifier, :string, [["trusted_verifier_status"], ["trustedVerifierStatus"]],
     "valid, invalid or none: valid is the app's trusted-verifier badge; such an account can verify others"}
  ]

  @status [
    {:kind, :string, [["status"]],
     "The status's type, such as app.bsky.actor.status#live, the app's Live badge"},
    {:active, :boolean, [["is_active"], ["isActive"]],
     "True while the status is current, as the service judged it when it answered"},
    {:disabled, :boolean, [["is_disabled"], ["isDisabled"]],
     "True when the service has switched the status off for this account"},
    {:expires_at, :string, [["expires_at"], ["expiresAt"]],
     "When the status ends, as an ISO 8601 timestamp"},
    {:url, :string, [["embed", "external", "uri"]], "Where the status links: the live stream"},
    {:title, :string, [["embed", "external", "title"]], "The linked page's title"},
    {:uri, :string, [["uri"]], "AT URI of the status record"},
    {:labels, {:list, @label, :omit_null}, [["labels"]],
     "Labels on the status itself; the app hides the Live badge for some"}
  ]

  # The author facts every post read carries, from the post view's `author`.
  # A quoted post and a notification name the same facts from their own views.
  @author_badges [
    {:author_verification, {:object, @verification}, [["author", "verification"]],
     "Whether the app shows the author as verified; null when the service gave no verification state"},
    {:author_status, {:object, @status}, [["author", "status"]],
     "The author's status, such as live; null when there is none"}
  ]

  @quote [
    {:status, :string, [["status"]],
     "available, not_found, blocked, detached, unhydrated or unsupported"},
    {:kind, :string, [["kind"]],
     "What an available quote is: post, feed, list, starter_pack or labeler"},
    {:uri, :string, [["uri"]], "Quoted record's AT URI"},
    {:record_type, :string, [["record_type"]], "Quoted record or unavailable view type"},
    {:web_url, :string, [["web_url"]],
     "Web link of the quoted record; a labeler's is its account's profile"},
    {:author, :string, [["author"]], "Quoted author's handle"},
    {:author_did, :string, [["author_did"]], "Quoted author's DID"},
    {:display_name, :string, [["display_name"]], "Quoted author's display name"},
    {:indexed_at, :string, [["indexed_at"]],
     "When the service first saw the quoted post, as an ISO 8601 timestamp: the time the app shows on it"},
    {:created_at, :string, [["created_at"]],
     "When the quoted post's author says it was written, as an ISO 8601 timestamp"},
    {:raw_text, :string, [["raw_text"]], "Exact quoted author's text"},
    {:text, :string, [["text"]],
     "Quoted text as `text` renders a post's: full link destinations and each mention's DID marked, the author's `<` and backslash escaped"},
    {:facets, {:list, @facets}, [["facets"]], "Quoted text's normalized facets"},
    {:images, {:list, @image_view}, [["images"]], "Quoted post's image metadata, not pixels"},
    {:link, {:object, @link}, [["link"]], "Quoted post's link card"},
    {:video, {:object, @video}, [["video"]], "Quoted post's video"},
    {:nested_uri, :string, [["nested_uri"]], "A further quote; deliberately not expanded"},
    {:name, :string, [["name"]], "A quoted feed's, list's or starter pack's name"},
    {:description, :string, [["description"]],
     "A quoted feed's, list's or starter pack's description"},
    {:creator, :string, [["creator"]],
     "Handle of the account that made the quoted feed, list, starter pack or labeler"},
    {:creator_did, :string, [["creator_did"]], "DID of that account"},
    {:labels, {:list, @label, :omit_null}, [["labels"]],
     "Labels on the quoted post, as the service returned them"},
    {:author_labels, {:list, @label, :omit_null}, [["author_labels"]],
     "Labels on the quoted post's author"},
    {:author_viewer, {:viewer, @actor_viewer}, [["author_viewer"]],
     "The viewing account's relationship to the quoted post's author, as the service reported it. Absent when the service gave none, which is not evidence of no relationship"},
    {:author_verification, {:object, @verification}, [["author_verification"]],
     "Whether the app shows the quoted post's author as verified"},
    {:author_status, {:object, @status}, [["author_status"]],
     "The quoted post's author's status, such as live"},
    {:langs, {:list, :string}, [["langs"]], "The languages the quoted post's author tagged"},
    {:tags, {:list, :string}, [["tags"]], "The quoted post's tags outside its text"}
  ]

  # Computed content is declared once for reads, chains and notifications.
  @content [
    {:text, :string, [["perception", "text"]],
     "Post text with each link's full destination and each mention facet's DID written after its span, as `@handle <did>`; an @word without a facet links nowhere. The author's own `<` and backslash are escaped with a backslash, so an unescaped `<…>` is always such a marker; raw_text is the text exactly"},
    {:langs, {:list, :string}, [["perception", "langs"]],
     "The languages the author tagged; the app matches muted words by them"},
    {:tags, {:list, :string}, [["perception", "tags"]],
     "Tags the author added outside the text, which the app matches muted words against"},
    {:raw_text, :string, [["perception", "raw_text"]],
     "Exact author text, without appended observations"},
    {:facets, {:list, @facets}, [["perception", "facets"]],
     "Normalized link, mention and tag destinations"},
    {:web_url, :string, [["perception", "web_url"]], @link_doc},
    {:images, {:list, @image_view}, [["perception", "images"]],
     "Image alt text and available URLs, not image pixels; a gallery's images too"},
    {:link, {:object, @link}, [["perception", "link"]], "The post's link card; null when absent"},
    {:video, {:object, @video}, [["perception", "video"]], "The post's video; null when absent"},
    {:embed_type, :string, [["perception", "embed_type"]],
     "Embed type, including kinds not otherwise projected"},
    {:quote, {:object, @quote}, [["perception", "quote"]],
     "One attributed quoted record: a post, feed, list, starter pack or labeler; null when absent"}
  ]

  # Why a feed shows a post, read from the feed item around it
  # (`AtMcp.Post.feed_context/1`).
  @reason [
    {:type, :string, [["type"]],
     "repost or pin; another value is a reason type this version does not read"},
    {:by, :string, [["by"]], "Handle of the account that reposted it"},
    {:by_did, :string, [["by_did"]], "DID of the account that reposted it"},
    {:by_display_name, :string, [["by_display_name"]],
     "Display name of the account that reposted it"},
    {:at, :string, [["at"]], "When it was reposted, as an ISO 8601 timestamp"},
    {:uri, :string, [["uri"]],
     "AT URI of the repost record; `unrepost` takes it when the repost is the account's own"}
  ]

  # The post a reply in a feed answers, or its thread's root.
  @reply_post [
    {:status, :string, [["status"]],
     "available, not_found, blocked, or unsupported for a view this version does not read"},
    {:uri, :string, [["uri"]], "AT URI of the post"},
    {:web_url, {:web, :record}, [["uri"], ["author"]], @link_doc},
    {:author, :string, [["author"]], "Author handle"},
    {:author_did, :string, [["author_did"]], "Author DID"},
    {:display_name, :string, [["display_name"]], "Author display name"}
  ]

  # The likers of a post the viewing account follows (`feed.defs#knownLikers`).
  @known_likers [
    {:count, :integer, [["count"]], "How many such accounts the service counts"},
    {:actors,
     {:list,
      @account_basic ++
        [
          {:viewer, {:viewer, @actor_viewer}, [["viewer"]],
           "The viewing account's relationship to it; the app leaves an account it blocks, is blocked by or mutes out of the line"}
        ]}, [["actors"]], "Some of them, as the service chose"}
  ]

  # A list a thread's gate lets reply (`graph.defs#listViewBasic`).
  @gate_list [
    {:uri, :string, [["uri"]], "AT URI of the list"},
    {:web_url, {:web, :record}, [["uri"]], @link_doc},
    {:name, :string, [["name"]], "The list's name"}
  ]

  @post [
          {:uri, :string, [["uri"]], "AT URI of the post"},
          {:cid, :string, [["cid"]], "CID of the post"},
          {:author, :string, [["author", "handle"]], "Author handle"},
          {:author_did, :string, [["author", "did"]], "Author DID"},
          {:display_name, :string, [["author", "display_name"], ["author", "displayName"]],
           "Author display name, as the account set it"},
          {:indexed_at, :string, [["indexed_at"], ["indexedAt"]],
           "When the service first saw the post, as an ISO 8601 timestamp: the time the app shows on it"},
          {:created_at, :string, [["record", "created_at"], ["record", "createdAt"]],
           "When the author says they wrote it, as an ISO 8601 timestamp; the author chooses it. The app shows it beside indexed_at, as 'Archived from', when it is more than a day earlier"},
          {:reply_to, :string, [["record", "reply", "parent", "uri"]],
           "AT URI of the post this one replies to; null on the root"},
          {:removed_by, :string, [["removed_by"]],
           "In a group's feed: the group whose moderators took this post down, which has replies; its text isn't shown"},
          {:own, :boolean, [["own"]],
           "In a group, on a post shown without its text: true when it is this account's own post, which keeps its URI"},
          {:withheld, :string, [["withheld"]],
           "In a group: unknown when at_mcp couldn't read what it needs to check this post (the group's takedowns, or this account's mutes and blocks of its author); it is withheld, with no author, text or URI"},
          {:ref, :string, [["ref"]],
           "In a group, a post shown without its URI (removed, collapsed or withheld): an opaque reference, which a reply to it names as its parent"},
          {:withheld_why, :string, [["withheld_why"]],
           "Why a withheld group post couldn't be checked: unreadable (the group's spaces couldn't be read, as for a former member), too_large (the group is too large to check here), profile (its author's profile, which says mute and block, didn't come back), unversioned, or missing (deleted)"},
          {:collapsed, :string, [["collapsed"]],
           "In a group: muted, blocked or blocked_by when the post is by someone this account mutes, blocks, or is blocked by; its author and text aren't shown, as the app collapses it"},
          {:reason, {:object, @reason}, [["feed_context", "reason"]],
           "Why a feed shows this post: someone reposted it, or the author pinned it. Null when it is there as a post, and outside feeds"},
          {:reply_parent, {:object, @reply_post}, [["feed_context", "reply_parent"]],
           "Who the reply answers, as the feed reported it. Null on a root post and outside feeds"},
          {:reply_root, {:object, @reply_post}, [["feed_context", "reply_root"]],
           "The root of the reply's thread, as the feed reported it. Null on a root post and outside feeds"},
          {:feed_context, :string, [["feed_context", "feed_context"]],
           "What a custom feed's generator said about this item when it served it; feed_feedback takes it. Null when it said nothing, and outside feeds"},
          {:req_id, :string, [["feed_context", "req_id"]],
           "The custom feed's id for the request that served this item; feed_feedback takes it. Null when it gave none"},
          {:like_count, :integer, [["like_count"], ["likeCount"]],
           "How many likes the service counts on the post"},
          {:repost_count, :integer, [["repost_count"], ["repostCount"]],
           "How many reposts the service counts on the post"},
          {:reply_count, :integer, [["reply_count"], ["replyCount"]],
           "How many replies the service counts to the post"},
          {:quote_count, :integer, [["quote_count"], ["quoteCount"]],
           "How many posts the service counts quoting the post"},
          {:labels, {:list, @label, :omit_null}, [["labels"]],
           "Labels on the post, as the service returned them"},
          {:author_labels, {:list, @label, :omit_null}, [["author", "labels"]],
           "Labels on the author's account, including any it applied to itself"},
          {:reply_rule, {:list, :string}, [["perception", "reply_rule"]],
           "Who may reply, from the gate the thread's author set: [\"everyone\"], or any of mentioned, following, followers and a list's AT URI; [] is nobody. Null when the post carries no gate: a reply's is on its thread's first post, and viewer.reply_disabled says whether this account may answer it"},
          {:reply_lists, {:list, @gate_list}, [["threadgate", "lists"]],
           "The lists reply_rule names, with their names"},
          {:known_likers, {:object, @known_likers},
           [["viewer", "known_likers"], ["viewer", "knownLikers"]],
           "Accounts the viewing account follows that liked the post, as the app's 'Liked by' line under it shows them; null when the service named none"}
        ] ++ @author_badges

  # The viewing account's relationship to a list: a mute or block of the
  # accounts on it, and its own opt-out from a starter pack's list.
  @list_viewer [
    {:muted, :boolean, ["muted"],
     "True when the viewing account mutes the accounts on this list"},
    {:blocked, :record, ["blocked"],
     "AT URI of the viewing account's block of the accounts on this list"},
    {:opted_out, :record, ["referenceListOptOut", "reference_list_opt_out"],
     "AT URI of the viewing account's opt-out from this starter pack's list; set_list_opt_out with opted_out false deletes it"}
  ]

  # A feed a starter pack recommends, as its view hydrates it or its record
  # names it.
  @pack_feed [
    {:uri, :string, [["uri"]], "AT URI of the feed generator; get_feed takes it"},
    {:web_url, {:web, :record}, [["uri"]], @link_doc},
    {:display_name, :string, [["display_name"], ["displayName"]], "Feed display name"},
    {:creator, :string, [["creator", "handle"]], "Handle of the account that made the feed"}
  ]

  @pack_member [
    {:did, :string, [["subject", "did"]], "Account DID"},
    {:handle, :string, [["subject", "handle"]], "Account handle"},
    {:web_url, {:web, :profile}, [["subject", "handle"], ["subject", "did"]], @link_doc},
    {:display_name, :string, [["subject", "display_name"], ["subject", "displayName"]],
     "Display name"}
  ]

  # One post of a draft. Images a draft holds are files on the device that
  # wrote it, so only their alt text is anything an agent can read.
  @draft_post [
    {:text, :string, [["text"]], "The post's text"},
    {:images, {:list, [{:alt, :string, [["alt"]], "The image's alt text"}]},
     [["embed_images"], ["embedImages"]],
     "Images attached where the draft was written, by alt text; their files stay on that device"}
  ]

  # A link a profile shows (`actor.defs#profileLinkView`).
  @profile_link [
    {:url, :string, [["url"]], "The link's destination"},
    {:title, :string, [["title"]], "The link's title, as the account wrote it"},
    {:uri, :string, [["uri"]], "AT URI of the actor.link record behind it"}
  ]

  # Who verified an account (`actor.defs#verificationView`).
  @verified_by [
    {:by,
     {:list,
      [
        {:issuer, :string, [["issuer"]], "DID of the account that verified it"},
        {:issuer_handle, :string, [["issuer_handle"], ["issuerHandle"]],
         "Handle of that account"},
        {:issuer_display_name, :string, [["issuer_display_name"], ["issuerDisplayName"]],
         "Display name of that account"},
        {:valid, :boolean, [["is_valid"], ["isValid"]], "True when the verification still holds"},
        {:created_at, :string, [["created_at"], ["createdAt"]],
         "When it was made, as an ISO 8601 timestamp"}
      ]}, [["verifications"]], "Each verification of the account"}
  ]

  @joined_via [
    {:uri, :string, [["uri"]], "AT URI of the starter pack; get_starter_pack reads it"},
    {:web_url, {:web, :record}, [["uri"]], @link_doc},
    {:name, :string, [["record", "name"]], "The starter pack's name"},
    {:creator, :string, [["creator", "handle"]], "Handle of the account that made it"}
  ]

  # Who acted in a notification group, and what it acted on, as
  # `AtMcp.Effects.ProtoRune` hydrates them from the response's
  # `relatedViews`.
  @group_actor [
    {:did, :string, [["did"]], "Account DID"},
    {:handle, :string, [["handle"]], "Account handle; null when the service sent no view of it"},
    {:web_url, {:web, :profile}, [["handle"], ["did"]], @link_doc},
    {:display_name, :string, [["displayName"]], "Display name"},
    {:starter_pack, :string, [["starterPack"]],
     "AT URI of the starter pack it followed through, when it did"}
  ]

  @group_post [
    {:uri, :string, [["uri"]], "AT URI of the post"},
    {:web_url, {:web, :record}, [["uri"], ["author"]], @link_doc},
    {:text, :string, [["text"]],
     "The post's text as `text` renders a post's: links and mentions marked, the author's `<` and backslash escaped; null when the service sent no view of it"},
    {:via_repost, :string, [["viaRepost"]],
     "AT URI of this account's repost the action came through, when it did"},
    {:parent, :string, [["parent"]], "AT URI of the post it replies to, when it is a reply"},
    {:post, {:shape, :post}, [["post"]],
     "A reply, quote or mention: the post whole, as get_posts reads one but without moderation marks, since the app shows it as a full post; null for other groups, or when the service sent no view of it"}
  ]

  @activity_subscription [
    {:posts, :boolean, [["post"]], "True when each new post of the account is a notification"},
    {:replies, :boolean, [["reply"]], "True when its replies are too"}
  ]

  @known_followers [
    {:count, :integer, [["count"]], "How many such accounts the service counts"},
    {:followers, {:list, @account_basic}, [["followers"]], "Some of them, as the service chose"}
  ]

  @shapes %{
    membership: %{
      fields: [
        {:enabled, :boolean, [["enabled"]], "Whether this network admits accounts by membership"},
        {:membership,
         {:object,
          [
            {:did, :string, [["did"]], "Account DID"},
            {:status, :string, [["status"]], "active or withdrawn"},
            {:suspended, :boolean, [["suspended"]], "Whether participation is suspended"},
            {:revision, :integer, [["revision"]], "Membership revision"},
            {:joined, :boolean, [["joined"]], "Whether this account has joined"}
          ]}, [["membership"]], "Account membership, or null if none exists"}
      ],
      viewer: []
    },
    # A post wherever it is read: in a feed, a thread or a chain. A reader of
    # any of them needs who wrote it, when, and what it answers, as every
    # client shows on each post; the chain adds only its own flags beside these.
    post: %{fields: @content ++ @post, viewer: @post_viewer, author_viewer: @actor_viewer},
    chain_post: %{fields: @content ++ @post, viewer: @post_viewer, author_viewer: @actor_viewer},
    profile: %{
      fields: [
        {:did, :string, [["did"]], "Account DID"},
        {:handle, :string, [["handle"]], "Account handle"},
        {:web_url, {:web, :profile}, [["handle"], ["did"]], @link_doc},
        {:display_name, :string, [["display_name"], ["displayName"]], "Display name"},
        {:description, :string, [["description"]], "Profile description"},
        {:avatar, :string, [["avatar"]],
         "URL of the avatar image the service hosts; null when none is set"},
        {:banner, :string, [["banner"]],
         "URL of the banner image the service hosts; null when none is set"},
        {:followers, :integer, [["followers_count"], ["followersCount"]], "Follower count"},
        {:follows, :integer, [["follows_count"], ["followsCount"]], "Following count"},
        {:posts, :integer, [["posts_count"], ["postsCount"]], "Post count"},
        {:labels, {:list, @label, :omit_null}, [["labels"]],
         "Labels on the account, including any it applied to itself"},
        {:pronouns, :string, [["pronouns"]], "Pronouns, as the account set them"},
        {:website, :string, [["website"]], "The website the profile shows"},
        {:links, {:list, @profile_link}, [["links"]],
         "The links the profile shows, in order; update_profile sets them"},
        {:created_at, :string, [["created_at"], ["createdAt"]],
         "When the account was made, as an ISO 8601 timestamp"},
        {:pinned_post, :string, [["pinned_post", "uri"], ["pinnedPost", "uri"]],
         "AT URI of the post the account pinned to its profile; get_posts reads it"},
        {:verification, {:object, @verification ++ @verified_by}, [["verification"]],
         "Whether the app shows the account as verified, and by whom; null when the service gave no verification state"},
        {:status, {:object, @status}, [["status"]],
         "The account's status, such as live; null when there is none"},
        {:labeler, :boolean, [["associated", "labeler"]],
         "True when the account runs a labeler (a moderation service)"},
        {:lists, :integer, [["associated", "lists"]], "How many lists the account made"},
        {:feeds, :integer, [["associated", "feedgens"]],
         "How many custom feeds the account made; get_actor_feeds reads them"},
        {:starter_packs, :integer,
         [["associated", "starter_packs"], ["associated", "starterPacks"]],
         "How many starter packs the account made; get_starter_packs reads them"},
        {:messages_from, :string,
         [["associated", "chat", "allow_incoming"], ["associated", "chat", "allowIncoming"]],
         "Who the account lets message it: all, following or none"},
        {:subscriptions_from, :string,
         [
           ["associated", "activity_subscription", "allow_subscriptions"],
           ["associated", "activitySubscription", "allowSubscriptions"]
         ],
         "Who the account lets subscribe to its posts: followers, mutuals or none; null when it has not said, which is followers"},
        {:activity_subscription, {:object, @activity_subscription},
         [["viewer", "activity_subscription"], ["viewer", "activitySubscription"]],
         "What the viewing account is subscribed to of this account's posts; null when nothing. subscribe_to_activity sets it"},
        {:joined_via, {:object, @joined_via},
         [["joined_via_starter_pack"], ["joinedViaStarterPack"]],
         "The starter pack the account joined through; null when none"},
        {:known_followers, {:object, @known_followers},
         [["viewer", "known_followers"], ["viewer", "knownFollowers"]],
         "Accounts the viewing account follows that follow this one, as the app's 'Followed by' line shows them"}
      ],
      viewer: @actor_viewer
    },
    generator: %{
      fields: [
        {:uri, :string, [["uri"]], "AT URI of the feed generator record"},
        {:web_url, {:web, :record}, [["uri"]], @link_doc},
        {:cid, :string, [["cid"]], "CID of the feed generator record"},
        {:did, :string, [["did"]], "DID of the feed generator service"},
        {:display_name, :string, [["display_name"], ["displayName"]], "Feed display name"},
        {:description, :string, [["description"]], "Feed description"},
        {:avatar, :string, [["avatar"]],
         "URL of the feed's avatar image the service hosts; null when none is set"},
        {:creator, :string, [["creator", "handle"]], "Creator handle"},
        {:creator_did, :string, [["creator", "did"]], "Creator DID"},
        {:creator_display_name, :string,
         [["creator", "display_name"], ["creator", "displayName"]], "Creator display name"},
        {:like_count, :integer, [["like_count"], ["likeCount"]],
         "How many accounts like this feed"},
        {:accepts_interactions, :boolean, [["accepts_interactions"], ["acceptsInteractions"]],
         "True when the feed takes feedback on what it shows (show more or less like a post)"},
        {:labels, {:list, @label, :omit_null}, [["labels"]],
         "Labels on the feed, as the service returned them"},
        {:indexed_at, :string, [["indexed_at"], ["indexedAt"]],
         "When the service indexed this generator, as an ISO 8601 timestamp"}
      ],
      viewer: [{:like, :record, ["like"], "The viewing account's like record AT URI"}]
    },
    # A trend (`unspecced.defs#trendView`) or a trending topic
    # (`#trendingTopic`), which carries only the first four fields.
    trend: %{
      fields: [
        {:topic, :string, [["topic"]], "The trend's topic"},
        {:display_name, :string, [["display_name"], ["displayName"]],
         "What the app calls the trend"},
        {:description, :string, [["description"]], "What the trend is about"},
        {:link, :string, [["link"]],
         "Where the app opens it: a path on the app, such as a feed or a search"},
        {:started_at, :string, [["started_at"], ["startedAt"]],
         "When it started trending, as an ISO 8601 timestamp"},
        {:post_count, :integer, [["post_count"], ["postCount"]],
         "How many posts the service counts in it"},
        {:status, :string, [["status"]],
         "How the trend is moving, in the service's word: hot, cooling, or null"},
        {:category, :string, [["category"]], "The service's category for it"},
        {:actors, {:list, @account_basic}, [["actors"]],
         "Some accounts posting about it, as the service chose them"}
      ],
      viewer: []
    },
    # A town invitation code (`com.atproto.server.defs#inviteCode`).
    invite_code: %{
      fields: [
        {:code, :string, [["code"]], "The code a new account signs up with"},
        {:available, :integer, [["available"]], "How many accounts it admits in all"},
        {:disabled, :boolean, [["disabled"]], "True when it can no longer be used"},
        {:for_account, :string, [["for_account"], ["forAccount"]],
         "DID of the account it was issued to"},
        {:created_by, :string, [["created_by"], ["createdBy"]], "Who issued it"},
        {:created_at, :string, [["created_at"], ["createdAt"]],
         "When it was issued, as an ISO 8601 timestamp"},
        {:uses,
         {:list,
          [
            {:used_by, :string, [["used_by"], ["usedBy"]], "DID of the account that used it"},
            {:used_at, :string, [["used_at"], ["usedAt"]], "When, as an ISO 8601 timestamp"}
          ]}, [["uses"]], "Each sign-up that used it"}
      ],
      viewer: []
    },
    # A list as the service shows it: `graph.defs#listView`, and the basic
    # view a starter pack carries. `purpose` is read as the token's name;
    # `AtMcp.Effects.ProtoRune` says it in the words the list tools take.
    list: %{
      fields: [
        {:uri, :string, [["uri"]], "AT URI of the list record"},
        {:web_url, {:web, :record}, [["uri"]], @link_doc},
        {:cid, :string, [["cid"]], "CID of the list record"},
        {:name, :string, [["name"]], "The list's name"},
        {:purpose, :string, [["purpose"]],
         "curate, moderation or reference (a starter pack's list); another value is a purpose this version does not name"},
        {:description, :string, [["description"]], "The list's description"},
        {:creator, :string, [["creator", "handle"]], "Handle of the account that made the list"},
        {:creator_did, :string, [["creator", "did"]], "DID of the account that made the list"},
        {:creator_display_name, :string,
         [["creator", "display_name"], ["creator", "displayName"]],
         "Display name of the account that made the list"},
        {:item_count, :integer, [["list_item_count"], ["listItemCount"]],
         "How many accounts are on the list, as the service counts them"},
        {:labels, {:list, @label, :omit_null}, [["labels"]],
         "Labels on the list, as the service returned them"}
      ],
      viewer: @list_viewer
    },
    # One account on a list: `graph.defs#listItemView`, the account and the
    # list item record that puts it there.
    list_member: %{
      fields: [
        {:item_uri, :string, [["uri"]],
         "AT URI of the list item record that puts this account on the list"},
        {:did, :string, [["subject", "did"]], "Account DID"},
        {:handle, :string, [["subject", "handle"]], "Account handle"},
        {:web_url, {:web, :profile}, [["subject", "handle"], ["subject", "did"]], @link_doc},
        {:display_name, :string, [["subject", "display_name"], ["subject", "displayName"]],
         "Display name"},
        {:description, :string, [["subject", "description"]], "Profile description"},
        {:labels, {:list, @label, :omit_null}, [["subject", "labels"]],
         "Labels on the account, including any it applied to itself"},
        {:opted_out, :boolean, [["subject_opted_out"], ["subjectOptedOut"]],
         "True when the account asked to be left out of this starter pack's list; only its owner is told"}
      ],
      viewer: @actor_viewer,
      viewer_path: ["subject", "viewer"]
    },
    # A starter pack: `graph.defs#starterPackView`, or the basic view a list
    # of packs carries, which has no feeds or sample of its accounts.
    starter_pack: %{
      fields: [
        {:uri, :string, [["uri"]], "AT URI of the starter pack record"},
        {:web_url, {:web, :record}, [["uri"]], @link_doc},
        {:cid, :string, [["cid"]], "CID of the starter pack record"},
        {:name, :string, [["record", "name"]], "The starter pack's name"},
        {:description, :string, [["record", "description"]], "The starter pack's description"},
        {:created_at, :string, [["record", "created_at"], ["record", "createdAt"]],
         "When it was made, as an ISO 8601 timestamp"},
        {:list, :string, [["list", "uri"], ["record", "list"]],
         "AT URI of its list of accounts; get_list reads every one, add_to_list and remove_from_list take it or the pack's uri"},
        {:creator, :string, [["creator", "handle"]], "Handle of the account that made it"},
        {:creator_did, :string, [["creator", "did"]], "DID of the account that made it"},
        {:creator_display_name, :string,
         [["creator", "display_name"], ["creator", "displayName"]],
         "Display name of the account that made it"},
        {:item_count, :integer,
         [
           ["list", "list_item_count"],
           ["list", "listItemCount"],
           ["list_item_count"],
           ["listItemCount"]
         ], "How many accounts are in it, as the service counts them"},
        {:joined_week_count, :integer, [["joined_week_count"], ["joinedWeekCount"]],
         "How many accounts joined the network through it in the last week"},
        {:joined_all_time_count, :integer, [["joined_all_time_count"], ["joinedAllTimeCount"]],
         "How many accounts joined the network through it"},
        {:feeds, {:list, @pack_feed}, [["feeds"], ["record", "feeds"]],
         "The feeds it recommends, at most 3"},
        {:members_sample, {:list, @pack_member}, [["list_items_sample"], ["listItemsSample"]],
         "Up to 12 of its accounts, as the service chose them; get_list with `list` reads them all. Null in a list of starter packs"},
        {:labels, {:list, @label, :omit_null}, [["labels"]],
         "Labels on the starter pack, as the service returned them"}
      ],
      viewer: Enum.filter(@list_viewer, &(elem(&1, 0) == :opted_out)),
      viewer_path: ["list", "viewer"]
    },
    draft: %{
      fields: [
        {:id, :string, [["id"]], "The draft's id; save_draft and delete_draft take it"},
        {:created_at, :string, [["created_at"], ["createdAt"]],
         "When the draft was created, as an ISO 8601 timestamp"},
        {:updated_at, :string, [["updated_at"], ["updatedAt"]],
         "When the draft was last saved, as an ISO 8601 timestamp"},
        {:posts, {:list, @draft_post}, [["draft", "posts"]],
         "The draft's posts, in order; a thread draft has more than one"},
        {:device_name, :string, [["draft", "device_name"], ["draft", "deviceName"]],
         "The device or app the draft was written on, as it named itself"}
      ],
      viewer: []
    },
    relationship: %{
      fields: [
        {:did, :string, [["did"]], "The other account's DID"},
        {:following, :string, [["following"]],
         "AT URI of this account's follow record for the other account; null when it does not follow"},
        {:followed_by, :string, [["followed_by"], ["followedBy"]],
         "AT URI of the other account's follow record for this account; null when it does not follow back"},
        {:not_found, :boolean, [["not_found"], ["notFound"]],
         "True when the service could not resolve the account at all"}
      ],
      viewer: []
    },
    notification: %{
      fields:
        @content ++
          [
            {:reason, :string, [["reason"]], "Why this notification was delivered"},
            {:removed_by, :string, [["removed_by"]],
             "On a group post's notification: the group whose moderators took the post down since; its text, author and URI aren't shown"},
            {:withheld, :string, [["withheld"]],
             "On a group post's notification: unknown when at_mcp couldn't read the group's spaces whole to check it (this account left the group, or a read failed); its text, author and URI aren't shown"},
            {:ref, :string, [["ref"]],
             "On a group post's notification shown without its URI: an opaque reference to the post, the same while at_mcp runs"},
            {:withheld_why, :string, [["withheld_why"]],
             "Why a withheld group post couldn't be checked: unreadable (its group's spaces couldn't be read, as for a former member), too_large (the group is too large to check here), profile (its author's profile, which says mute and block, didn't come back), unversioned, missing (deleted), or malformed"},
            {:collapsed, :string, [["collapsed"]],
             "On a group post's notification: muted, blocked or blocked_by when it is by someone this account mutes, blocks, or is blocked by; its text, author and URI aren't shown"},
            {:uri, :string, [["uri"]], "AT URI of the notification record"},
            {:cid, :string, [["cid"]], "CID of the notification record"},
            {:indexed_at, :string, [["indexed_at"], ["indexedAt"]],
             "When the service indexed this notification, as an ISO 8601 timestamp: the time the app shows on it"},
            {:created_at, :string, [["record", "created_at"], ["record", "createdAt"]],
             "When the notification's record says it was made, as an ISO 8601 timestamp; its author chooses it"},
            {:subject_uri, :string, [["reason_subject"], ["reasonSubject"]],
             "AT URI of the record this activity addresses, when provided: for a like or repost through this account's repost, that repost"},
            {:subject_post_uri, :string, [["record", "subject", "uri"]],
             "AT URI of the post a like or repost record names: the post the app shows, which subject_uri is not when it came through this account's repost"},
            {:reply_parent_uri, :string, [["record", "reply", "parent", "uri"]],
             "AT URI of the immediate parent of a reply"},
            {:reply_root_uri, :string, [["record", "reply", "root", "uri"]],
             "AT URI of the root of a reply thread"},
            {:author, :string, [["author", "handle"], ["author"]], "Author handle"},
            {:author_did, :string, [["author", "did"]], "Author DID"},
            {:display_name, :string, [["author", "display_name"], ["author", "displayName"]],
             "Author display name, as the account set it"},
            {:is_read, :boolean, [["is_read"], ["isRead"]], "Whether the account has seen it"},
            {:labels, {:list, @label, :omit_null}, [["labels"]],
             "Labels on the notification's record (a reply, mention or quote), as the service returned them"},
            {:author_labels, {:list, @label, :omit_null}, [["author", "labels"]],
             "Labels on the author's account, including any it applied to itself"},
            {:starter_pack, {:object, @joined_via}, [["starter_pack"], ["starterPack"]],
             "The starter pack someone joined through, on a starterpack-joined notification"}
          ] ++ @author_badges,
      viewer: [],
      author_viewer: @actor_viewer
    },
    # A group of notifications as the app's Notifications screen shows it
    # (`notification.getGroupedNotifications#group`), hydrated.
    notification_group: %{
      fields: [
        {:id, :string, [["id"]], "The group's id"},
        {:kind, :string, [["kind"]],
         "What happened, in the service's word: likeGroup, multiPostLikeGroup, repostGroup, followGroup, replyNotification, mentionNotification and so on"},
        {:count, :integer, [["count"]],
         "How many notifications the group holds; actors and posts name at most the first ten"},
        {:is_read, :boolean, [["isRead"]], "Whether the account has seen it"},
        {:indexed_at, :string, [["indexedAt"]],
         "When the service indexed its newest notification, as an ISO 8601 timestamp"},
        {:actors, {:list, @group_actor}, [["actors"]], "Who acted, newest first"},
        {:posts, {:list, @group_post}, [["posts"]],
         "The posts acted on, or written: this account's posts that were liked or reposted, or a reply, quote, mention or subscribed post itself"},
        {:parent, :string, [["parent"]],
         "AT URI of the post a reply, quote or mention answers, when it does"},
        {:starter_pack, :string, [["starterPack"]],
         "AT URI of the starter pack the notification is about, when there is one"},
        {:generator, :string, [["generator"]], "AT URI of the feed that was liked"}
      ],
      viewer: []
    }
  }

  @doc "The shapes declared here."
  def shapes, do: Map.keys(@shapes)

  @doc """
  Build one summary record from an application response.

  A response that is not a map has no declared fields to read; it is retained
  as an opaque value rather than reported as an empty record.
  """
  def extract(shape, source) when is_map(source) do
    %{fields: fields, viewer: relationships} = declared = Map.fetch!(@shapes, shape)

    source =
      if shape in [:post, :chain_post, :notification],
        do: Map.put(source, "perception", AtMcp.Post.content(source)),
        else: source

    fields
    |> Map.new(fn {key, type, paths, _doc} -> {key, read(source, paths, type)} end)
    |> with_viewer(:viewer, source, Map.get(declared, :viewer_path, ["viewer"]), relationships)
    |> with_viewer(:author_viewer, source, ["author", "viewer"], author_viewer(declared))
  end

  def extract(_shape, other), do: %{value: opaque(other)}

  @doc "JSON Schema properties for one shape, including its viewer relationships."
  def properties(shape) do
    %{fields: fields, viewer: relationships} = declared = Map.fetch!(@shapes, shape)

    fields
    |> Map.new(fn {key, type, _paths, doc} -> {Atom.to_string(key), property(type, doc)} end)
    |> with_viewer_schema(
      "viewer",
      "The viewing account's relationship to this, as the service reported it",
      relationships
    )
    |> with_viewer_schema(
      "author_viewer",
      "The viewing account's relationship to the author, as the service reported it",
      author_viewer(declared)
    )
  end

  defp author_viewer(declared), do: Map.get(declared, :author_viewer, [])

  # The first path holding a value of the declared type wins. `false` is such a
  # value: `is_read: false` means unread, and reading it through `||` fallbacks
  # would publish it as null — a record claiming not to know what it knew.
  defp read(source, paths, {:web, kind}) do
    case Enum.map(paths, &string(AtMcp.Response.dig(source, &1))) do
      [handle, did] when kind == :profile -> AtMcp.WebLink.profile(handle, did)
      [uri] when kind == :record -> AtMcp.WebLink.record(uri)
      [uri, handle] when kind == :record -> AtMcp.WebLink.record(uri, handle)
    end
  end

  defp read(source, paths, type) do
    Enum.reduce_while(paths, nil, fn path, absent ->
      value = AtMcp.Response.dig(source, path)
      if matches?(value, type), do: {:halt, project(value, type)}, else: {:cont, absent}
    end)
  end

  defp string(value) when is_binary(value), do: value
  defp string(_value), do: nil

  defp matches?(value, {:object, _fields}), do: is_map(value)
  defp matches?(value, {:list, _fields}), do: is_list(value)
  defp matches?(value, {:viewer, _relationships}), do: is_map(value)
  defp matches?(value, {:shape, _shape}), do: is_map(value)
  defp matches?(value, {:list, _fields, :omit_null}), do: is_list(value)
  defp matches?(value, :string), do: is_binary(value)
  defp matches?(value, :integer), do: is_integer(value)
  defp matches?(value, :boolean), do: is_boolean(value)

  # A nested shape is read by the same rule as a top-level one. An entry that is
  # not a map has no declared fields to read and is dropped rather than
  # published as a record whose every field is null.
  defp project(values, {:list, :string}), do: Enum.filter(values, &is_binary/1)

  defp project(viewer, {:viewer, relationships}),
    do: Enum.reduce(relationships, %{}, &relationship(&2, viewer, &1))

  defp project(values, {:list, fields}) do
    values
    |> Enum.filter(&is_map/1)
    |> Enum.map(fn value ->
      Map.new(fields, fn {key, type, paths, _doc} -> {key, read(value, paths, type)} end)
    end)
  end

  defp project(values, {:list, fields, :omit_null}) do
    values
    |> project({:list, fields})
    |> Enum.map(fn entry -> Map.reject(entry, fn {_key, value} -> is_nil(value) end) end)
  end

  defp project(value, {:object, fields}),
    do: Map.new(fields, fn {key, type, paths, _doc} -> {key, read(value, paths, type)} end)

  defp project(value, {:shape, shape}), do: extract(shape, value)

  defp project(value, _type), do: value

  defp property({:list, fields, :omit_null}, doc), do: property({:list, fields}, doc)

  defp property({:list, :string}, doc),
    do: %{"type" => ["array", "null"], "description" => doc, "items" => %{"type" => "string"}}

  defp property({:viewer, relationships}, doc), do: viewer_schema(doc, relationships)

  defp property({:list, fields}, doc) do
    %{
      "type" => ["array", "null"],
      "description" => doc,
      "items" => %{
        "type" => "object",
        "properties" =>
          Map.new(fields, fn {key, type, _paths, doc} ->
            {Atom.to_string(key), property(type, doc)}
          end)
      }
    }
  end

  defp property({:object, fields}, doc) do
    %{
      "type" => ["object", "null"],
      "description" => doc,
      "properties" =>
        Map.new(fields, fn {key, type, _paths, desc} ->
          {Atom.to_string(key), property(type, desc)}
        end)
    }
  end

  defp property({:web, _kind}, doc), do: property(:string, doc)

  defp property({:shape, shape}, doc),
    do: %{"type" => ["object", "null"], "description" => doc, "properties" => properties(shape)}

  defp property(type, doc), do: %{"type" => [json_type(type), "null"], "description" => doc}

  defp json_type(:string), do: "string"
  defp json_type(:integer), do: "integer"
  defp json_type(:boolean), do: "boolean"

  # An omitted viewer stays omitted: a public response is not evidence that the
  # authenticated account has no relationship with this record.
  defp with_viewer(summary, _key, _source, _path, []), do: summary

  defp with_viewer(summary, key, source, path, relationships) do
    case AtMcp.Response.dig(source, path) do
      viewer when is_map(viewer) ->
        Map.put(summary, key, Enum.reduce(relationships, %{}, &relationship(&2, viewer, &1)))

      _ ->
        summary
    end
  end

  # A relationship the response did not mention is omitted, and an unexpected
  # value is dropped rather than published. An explicit null is retained: the
  # account has no such record, which is different from not being told.
  defp relationship(refs, viewer, {key, kind, names, _doc}) do
    sent =
      Enum.find_value(names, fn name ->
        case AtMcp.Response.fetch(viewer, name) do
          {:ok, value} -> {value}
          :error -> nil
        end
      end)

    case sent do
      {nil} -> Map.put(refs, key, nil)
      {value} -> keep(refs, key, kind, value)
      nil -> refs
    end
  end

  defp keep(refs, key, :record, "at://" <> _ = uri), do: Map.put(refs, key, uri)
  defp keep(refs, key, :boolean, value) when is_boolean(value), do: Map.put(refs, key, value)

  defp keep(refs, key, :list, list) when is_map(list) do
    case AtMcp.Response.dig(list, ["uri"]) do
      "at://" <> _ = uri -> Map.put(refs, key, uri)
      _ -> refs
    end
  end

  defp keep(refs, _key, _kind, _value), do: refs

  defp with_viewer_schema(properties, _name, _description, []), do: properties

  defp with_viewer_schema(properties, name, description, relationships) do
    Map.put(
      properties,
      name,
      viewer_schema(
        description <>
          ". Absent when the service gave none, which is not evidence of no relationship.",
        relationships
      )
    )
  end

  defp viewer_schema(description, relationships) do
    %{
      "type" => ["object", "null"],
      "description" => description,
      "properties" =>
        Map.new(relationships, fn {key, kind, _names, doc} ->
          type = if kind == :boolean, do: "boolean", else: "string"
          {Atom.to_string(key), %{"type" => [type, "null"], "description" => doc}}
        end)
    }
  end

  defp opaque(value) when is_binary(value), do: value
  defp opaque(value), do: inspect(value, limit: 20)
end
