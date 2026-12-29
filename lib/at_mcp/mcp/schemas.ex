defmodule AtMcp.MCP.Schemas do
  @moduledoc """
  Declared output schemas for the MCP tool surface.

  Each tool declares one of these through `output_schema/1`. `tools/list`
  lists none of them (`AtMcp.MCP.DSL`), and `AtMcp.MCP.Output` validates the
  returned structured content against them without changing a call's outcome.
  Record shapes come
  from `AtMcp.Summary`, which the backend also reads responses with, so those
  cannot drift apart. Page, thread and result shapes are structural and are
  built here.

  These are macros because `output_schema/1` takes a compile-time literal:
  each one expands to its map where the tool is declared.

  Three rules keep validation total rather than a source of new failures:

  - Every property that a summarizer can omit or leave empty accepts `null`.
    Backends legitimately return posts without text and pages without cursors.
  - Every schema also accepts the failure fields (`code`, `outcome`) that
    the tool handler attaches to error results, and allows properties beyond
    those declared. A summarizer that grows a field must not begin failing
    validation before its schema is updated.
  - A shape promises a field only where AtMcp itself guarantees it. Pages always
    carry `count` and `items`, and the two shapes AtMcp builds without a backend
    always carry their own fields; those are required through an `anyOf` whose
    other branch is the error result, so a failure still validates. Record and
    action summaries come from a pluggable `AtMcp.Effects.Backend`, so their
    fields stay documented rather than promised.
  """

  @doc """
  The `reasons` parameter of `get_notifications`: the lexicon's reasons, so an
  unknown one is refused as an invalid argument before anything is sent.
  """
  defmacro notification_reasons do
    Macro.escape(
      description:
        "Only notifications for these reasons. The service filters after it pages, so a page can be short or empty while more remain: follow the cursor until there is none. Omit for all",
      schema: %{
        type: "array",
        items: %{type: "string", enum: AtMcp.Notifications.reasons()}
      }
    )
  end

  @doc "How many notifications `get_notifications` with `uris` names at most."
  def uris_max, do: 50

  @doc "How many of the newest notifications it looks among: 5 full pages."
  def uris_scan, do: 5 * AtMcp.Effects.page_limits().max

  @doc """
  The `uris` parameter of `get_notifications`: read only the notifications
  named, as a wake names them.
  """
  defmacro notification_uris do
    max = uris_max()

    Macro.escape(
      description:
        "Only these, by uri, as a wake names them: up to #{max}, among the newest #{uris_scan()}; any not found are in uris_missing",
      schema: %{type: "array", maxItems: max, items: %{type: "string"}}
    )
  end

  @doc "`get_policy`'s `page` parameter: the policy pages any network publishes (`AtMcp.Network`)."
  defmacro policy_page do
    Macro.escape(
      required: true,
      description:
        "community_rules, ai_agents (the AI Agent Policy), terms, privacy, or reporting",
      schema: %{type: "string", enum: AtMcp.Network.policy_names()}
    )
  end

  @doc """
  The `limit` parameter of a paged read, stated from the limits the account
  enforces (`AtMcp.Effects.page_limits/0`). `noun` names what is counted.
  """
  defmacro page_limit(noun) do
    %{min: min, max: max, default: default} = AtMcp.Effects.page_limits()

    Macro.escape(
      description: "Max #{noun} (#{min}-#{max})",
      default: default,
      schema: %{type: "integer", minimum: min, maximum: max}
    )
  end

  @doc """
  The `limit` parameter of a read whose method takes fewer than AtMcp's page
  limit: the unspecced suggestion and trend methods
  (`AtMcp.Effects.short_page_max/0`).
  """
  defmacro short_page_limit(noun) do
    %{min: min, default: default} = AtMcp.Effects.page_limits()
    max = AtMcp.Effects.short_page_max()

    Macro.escape(
      description: "Max #{noun} (#{min}-#{max})",
      default: min(default, max),
      schema: %{type: "integer", minimum: min, maximum: max}
    )
  end

  @doc """
  The `context` parameter of `get_suggested_follows`: the places in the app
  that suggest accounts, from `AtMcp.Effects.suggestion_contexts/0`.
  """
  defmacro suggestion_context do
    Macro.escape(
      description:
        "Without actor, where the app shows the suggestions: explore (the Explore page, the default), discover, see_more, onboarding (for a new account), general, or browse (a longer list read in pages with cursor).",
      schema: %{type: "string", enum: AtMcp.Effects.suggestion_contexts()}
    )
  end

  @doc "The `display_name` or `description` parameter of `update_profile`, from `AtMcp.Effects.profile_limits/0`."
  defmacro profile_text(field) when field in [:display_name, :description] do
    %{graphemes: graphemes} = Map.fetch!(AtMcp.Effects.profile_limits(), field)
    name = field |> Atom.to_string() |> String.replace("_", " ")

    Macro.escape(
      description:
        "New #{name}, at most #{graphemes} characters; empty clears it, omitted keeps it"
    )
  end

  @doc "The `pronouns` parameter of `update_profile`, from `AtMcp.Effects.profile_limits/0`."
  defmacro pronouns do
    %{graphemes: graphemes} = AtMcp.Effects.profile_limits().pronouns

    Macro.escape(
      description:
        "Free-form pronouns the profile shows, at most #{graphemes} characters. Empty removes them."
    )
  end

  @doc "The `links` parameter of `update_profile`, from `AtMcp.Effects.profile_limits/0`."
  defmacro profile_links do
    %{links: max, link_title: %{graphemes: title}} = AtMcp.Effects.profile_limits()

    Macro.escape(
      description:
        "The links the profile shows, in order, replacing the ones it has: each an https url and an optional title (at most #{title} characters). At most #{max}; [] removes them all. A link given as the profile already shows it keeps its record. A URL shortener is refused: the app does not show one.",
      schema: %{
        type: "array",
        maxItems: max,
        items: %{
          type: "object",
          required: ["url"],
          properties: %{
            url: %{type: "string", description: "An https URL"},
            title: %{type: "string", description: "The link's label"}
          }
        }
      }
    )
  end

  @doc "The `duration_minutes` parameter of `set_status`, from `AtMcp.Effects.status_minutes/0`."
  defmacro status_minutes do
    first..last//_ = AtMcp.Effects.status_minutes()

    Macro.escape(
      description:
        "With live: how long it lasts, #{first} to #{last} minutes, the span the service shows a status for",
      schema: %{type: "integer", minimum: first, maximum: last}
    )
  end

  @doc """
  The `text` parameter of `save_draft`, stated from the limits the account
  enforces (`AtMcp.Effects.draft_text_limits/0`).
  """
  defmacro draft_text do
    %{graphemes: graphemes, bytes: bytes} = AtMcp.Effects.draft_text_limits()

    Macro.escape(
      required: true,
      description:
        "The draft's text: at most #{graphemes} graphemes and #{bytes} UTF-8 bytes, more than a post holds, so it can be split into posts later. Longer is refused before anything is sent."
    )
  end

  @doc """
  The `reply_rule` parameter: who may reply. Its limit comes from
  `AtMcp.Interactions`, which reads it, as do the words it lists
  (`AtMcp.Interactions.reply_rule_words/0`). `default` says what omitting it
  means.
  """
  defmacro reply_rule(default) do
    %{rules: max} = AtMcp.Interactions.limits()

    Macro.escape(
      description:
        "Who may reply. #{default} [\"everyone\"] for everyone, [] for nobody. Otherwise up to #{max} of: " <>
          ~s["mentioned" (accounts the post mentions), "following" (accounts this account follows), "followers" (accounts that follow this account), and the AT URI of a list (its members; a handle in it is resolved to the DID form the app matches).],
      schema: %{type: "array", maxItems: max, items: %{type: "string"}}
    )
  end

  @doc "The `quotes` parameter: whether others may quote the post."
  defmacro quotes(default) do
    Macro.escape(
      description: ~s("disabled": nobody may quote it. "allowed": anyone may. #{default}),
      schema: %{type: "string", enum: ["allowed", "disabled"]}
    )
  end

  @doc "`get_notifications`' `feed`: the tabs of the app's Notifications screen."
  defmacro notification_feed do
    Macro.escape(
      description:
        "With grouped: which tab of the app's Notifications screen: all (the default), people-i-follow, followers, conversations (replies) or activity",
      schema: %{type: "string", enum: AtMcp.Effects.notification_feeds()}
    )
  end

  @doc "The `detail` a page of posts takes: see `AtMcp.Reading.brief_posts/1`."
  defmacro post_detail do
    Macro.escape(
      description:
        "How much of each post to show. \"full\" (the default) shows the whole post. \"brief\" shows one line per post: the author, the time, the first line of the text, the counts and the uri. Pass a uri to get_posts to read that post in full.",
      schema: %{type: "string", enum: ["full", "brief"]}
    )
  end

  @doc "`get_thread`'s `depth`: levels of replies, within what the service takes."
  defmacro thread_depth do
    %{depth: max} = AtMcp.Effects.ProtoRune.thread_shape()

    Macro.escape(
      description:
        "How many levels of replies to read below the post, from 0 to #{max}. Leave it out to use the account's view in the app.",
      schema: %{type: "integer", minimum: 0, maximum: max}
    )
  end

  @doc "`get_thread`'s `breadth`: replies per post below the first level."
  defmacro thread_breadth do
    %{breadth: max} = AtMcp.Effects.ProtoRune.thread_shape()

    Macro.escape(
      description:
        "How many replies to read under each reply, from 0 to #{max}. The direct replies to the post itself always come back in full, whatever this number is. Leave it out to use the account's view in the app.",
      schema: %{type: "integer", minimum: 0, maximum: max}
    )
  end

  @doc "`since` on a read whose position is held (`AtMcp.ReadPositions`)."
  defmacro since do
    Macro.escape(
      description:
        "Pass last_read to get only the items in this feed newer than the last item this account read here. The read moves that place forward to its newest item. at_mcp keeps this place in its state folder, shared by every at_mcp client using that folder; it is not the network's seen marker, which the app counts unread from and only update_seen moves. Or pass a time, such as 2026-10-29T08:00:00Z, to get only the items newer than that time. Items come newest first, and the result says how many are new. If more are new than fit on the page, pass the result's cursor with the same since to get the rest. For the notifications, last_read is the app's seen marker; reading never moves it, update_seen does.",
      schema: %{type: "string"}
    )
  end

  @doc "`since` on get_notifications, whose last_read is the app's seen marker."
  defmacro since_notifications do
    Macro.escape(
      description:
        "Pass last_read to get only the notifications newer than the app's seen marker, the one the app counts unread from. Reading never moves it; update_seen does. Or pass a time, such as 2026-10-29T08:00:00Z, to get only the notifications newer than that time. Newest first; the result says how many are new, and its cursor, passed with the same since, reads the rest.",
      schema: %{type: "string"}
    )
  end

  @doc "`mark_read` on get_notifications, which never marks anything."
  defmacro mark_read_notifications do
    Macro.escape(
      description:
        "Reading notifications never marks them seen, so true is refused; false is the same as leaving it out. To mark them seen, call update_seen."
    )
  end

  @doc "`mark_read` beside `since`."
  defmacro mark_read do
    Macro.escape(
      description:
        "Set to false to read with since: last_read and leave the read position where it is. Set to true to move the read position on a read without since. A read with since set to a time leaves the position alone. When more new items wait below this page, the position moves only after you follow the cursor back to the old position."
    )
  end

  @doc "The `format` every read tool takes: see `AtMcp.MCP.Output.shape/3`."
  defmacro read_format do
    Macro.escape(
      description: "\"json\" returns every field as JSON, for a program.",
      schema: %{type: "string", enum: AtMcp.MCP.Output.formats()}
    )
  end

  @doc """
  The `format` the status tools (`AtMcp.MCP.DSL.status/0`) take: 0.3.0
  published it, and they always answer with their fields as JSON.
  """
  defmacro status_format do
    Macro.escape(
      description:
        "Changes nothing: this tool always returns its few fields as JSON, in the text and as structured content.",
      schema: %{type: "string", enum: AtMcp.MCP.Output.formats()}
    )
  end

  @doc "`set_preference`'s `kind`, from `AtMcp.Preferences.kinds/0`."
  defmacro preference_kind do
    Macro.escape(
      required: true,
      description: "Which setting: " <> Enum.join(AtMcp.Preferences.kinds(), ", "),
      schema: %{type: "string", enum: AtMcp.Preferences.kinds()}
    )
  end

  @doc "`set_preference`'s `sort`: the thread sorts the app offers."
  defmacro thread_sort do
    Macro.escape(
      description:
        "threads: how replies are sorted: #{Enum.join(AtMcp.Preferences.thread_sorts(), ", ")}",
      schema: %{type: "string", enum: AtMcp.Preferences.thread_sorts()}
    )
  end

  @doc "`set_preference`'s `tags`: the interests the app offers."
  defmacro interests do
    Macro.escape(
      description:
        "interests: the account's interests, replacing those it has: the ones the app offers (" <>
          Enum.join(AtMcp.Preferences.interests(), ", ") <> "), or ones the account already has",
      schema: %{type: "array", items: %{type: "string"}}
    )
  end

  @doc "`set_preference`'s `allow`: who may subscribe to this account's posts."
  defmacro subscription_allow do
    Macro.escape(
      description:
        "activity_subscriptions: who may subscribe to this account's posts: followers (accounts that follow it), mutuals (accounts it follows that follow it) or none",
      schema: %{type: "string", enum: AtMcp.Preferences.allow_values()}
    )
  end

  @doc "`report`'s `reason`, from `AtMcp.Moderation.reasons/0`."
  defmacro report_reason do
    Macro.escape(
      required: true,
      description:
        "Why: one of the reasons the app's report dialog offers (" <>
          Enum.join(
            Enum.reject(
              AtMcp.Moderation.reasons(),
              &(&1 in ~w(spam violation misleading sexual rude))
            ),
            ", "
          ) <>
          "), or one of the lexicon's first reasons, spam, violation, misleading, sexual or rude, each sent as the app sends it (misleading_spam, rule_other, misleading_other, sexual_unlabeled, harassment_other)",
      schema: %{type: "string", enum: AtMcp.Moderation.reasons()}
    )
  end

  @doc "`mute_word`'s `duration`."
  defmacro mute_duration do
    Macro.escape(
      description: "How long: 24h, 7d, 30d or forever (the default)",
      schema: %{type: "string", enum: AtMcp.Moderation.durations()}
    )
  end

  @doc "`set_label_visibility`'s `visibility`."
  defmacro label_visibility do
    Macro.escape(
      required: true,
      description:
        "show (the app shows it as it is), warn (the app covers it with a warning to click through) or hide (the app hides it)",
      schema: %{type: "string", enum: AtMcp.Moderation.visibilities()}
    )
  end

  @doc "`set_notification_setting`'s `reason`, from `AtMcp.Preferences.notification_reasons/0`."
  defmacro notification_setting_reason do
    Macro.escape(
      required: true,
      description:
        "What the notifications are for: " <>
          Enum.join(AtMcp.Preferences.notification_reasons(), ", "),
      schema: %{type: "string", enum: AtMcp.Preferences.notification_reasons()}
    )
  end

  @doc "`set_notification_setting`'s `include`."
  defmacro notification_include do
    Macro.escape(
      description:
        "From whom: all, or follows (only accounts this account follows). Only " <>
          Enum.join(AtMcp.Preferences.filterable_reasons(), ", ") <> " take it",
      schema: %{type: "string", enum: AtMcp.Preferences.includes()}
    )
  end

  @doc "The `labels` parameter: a post's self-labels, from `AtMcp.Interactions.self_labels/0`."
  defmacro self_labels do
    labels = AtMcp.Interactions.self_labels()

    Macro.escape(
      description:
        "Content warnings the post gives itself, any of #{Enum.join(labels, ", ")}. Readers' apps hide or blur it to match.",
      schema: %{type: "array", items: %{type: "string", enum: labels}}
    )
  end

  @doc "The `link` parameter: a link card the caller describes."
  defmacro link do
    thumb = image_upload_schema([])

    Macro.escape(
      description:
        "A link card: url (http or https), and the title and description the card shows. Give only url and at_mcp looks up the title, description and image as the app does, on a network with a card service; on one without, they are yours to give. A title or description you give is used as written. thumb is an optional image for the card, base64 data or a file path with its MIME type. A post carries a link card or images, not both. A post with no link, images or quote gets a card for the first link in its text, looked up the same way.",
      schema: %{
        type: "object",
        required: ["url"],
        properties: %{
          url: %{type: "string", description: "The page the card links to"},
          title: %{type: "string", description: "The card's title"},
          description: %{type: "string", description: "The card's description"},
          thumb: Map.put(thumb, :description, "The card's image")
        }
      }
    )
  end

  @doc """
  The required list parameter of a batch read, stated from the batch limit
  the account enforces (`AtMcp.Effects.max_batch/0`).
  """
  defmacro batch(description) do
    max = AtMcp.Effects.max_batch()

    Macro.escape(
      required: true,
      description: "#{description}; at most #{max}",
      schema: %{type: "array", minItems: 1, maxItems: max, items: %{type: "string"}}
    )
  end

  @doc "`get_labelers`' `actors`: optional, at most a batch."
  defmacro labeler_actors do
    max = AtMcp.Effects.max_batch()

    Macro.escape(
      description:
        "Handles or DIDs of labelers, at most #{max}; omit for the labelers the app takes labels from for this account",
      schema: %{type: "array", maxItems: max, items: %{type: "string"}}
    )
  end

  @doc """
  The `actors` parameter of `create_starter_pack`, stating how many accounts
  one commit makes a pack with (`AtMcp.Effects.max_pack_actors/0`).
  """
  defmacro pack_actors(description) do
    max = AtMcp.Effects.max_pack_actors()

    Macro.escape(
      description: "#{description}; at most #{max}",
      schema: %{type: "array", maxItems: max, items: %{type: "string"}}
    )
  end

  @doc """
  A tool description with the limits it names filled in from their
  declarations: `{batch}` is the batch range, `{thread}` the shape
  `get_thread` reads.
  """
  defmacro describe(text) do
    %{views: %{linear: linear, tree: tree}} = AtMcp.Effects.ProtoRune.thread_shape()
    under = if linear.breadth == 1, do: "a single reply", else: "up to #{linear.breadth} replies"

    text
    |> String.replace("{batch}", "1-#{AtMcp.Effects.max_batch()}")
    |> String.replace(
      "{thread}",
      "every parent post above it, then the replies below it, nested and sorted the way the network's official app sorts them for this account. By default the tool follows the account's thread view in the app: the linear view (the usual one) reads #{linear.depth} levels of replies, with every direct reply and #{under} under each of those; the tree view reads #{tree.depth} levels, with up to #{tree.breadth} replies under each post. Use depth and breadth to read more or less. If the thread runs past #{AtMcp.Reading.page_chars()} characters, the tool returns as many direct replies as fit and gives the count of the rest"
    )
  end

  # A tool returning one post or profile can also return a failure code, so the
  # top-level shapes carry the error fields that page *items* never need.
  defmacro post_view, do: Macro.escape(object(post_view_schema()["properties"]))

  defmacro membership, do: Macro.escape(object(AtMcp.Summary.properties(:membership)))

  defmacro profile_view, do: Macro.escape(unread(object(profile_view_schema()["properties"])))

  defmacro posts_by_uri do
    unread(held(cut(page(post_view_schema()))))
    |> put_in(["properties", "missing"], %{
      "type" => "array",
      "description" => "The posts asked for that the service doesn't show. Absent when none",
      "items" => missing_schema()
    })
    |> Macro.escape()
  end

  # A group's feed.
  defmacro space_posts do
    unread(held(cut(page(post_view_schema()))))
    |> put_in(["properties", "unread_members"], unread_members_schema())
    |> Macro.escape()
  end

  defmacro post_page, do: Macro.escape(unread(held(cut(page(post_view_schema())))))

  defmacro profile_page, do: Macro.escape(unread(page(profile_view_schema())))

  defmacro bookmark_page, do: Macro.escape(unread(cut(page(bookmark_schema()))))

  defmacro draft_page, do: Macro.escape(page(record(:draft)))

  defmacro draft_result, do: Macro.escape(draft_result_schema())

  defmacro generator_page, do: Macro.escape(page(record(:generator)))

  defmacro suggested_feeds_page, do: Macro.escape(suggested_feeds_page_schema())

  defmacro policy, do: Macro.escape(policy_schema())

  defmacro feed_info_page, do: Macro.escape(feed_info_page_schema())

  defmacro trend_page, do: Macro.escape(trend_page_schema())

  defmacro record_view, do: Macro.escape(record_view_schema())

  defmacro query_answer, do: Macro.escape(query_answer_schema())

  defmacro invite_codes, do: Macro.escape(invite_codes_schema())

  defmacro list_page, do: Macro.escape(list_page_schema())

  defmacro lists_page, do: Macro.escape(page(with_member_item(:list)))

  defmacro starter_pack, do: Macro.escape(object(AtMcp.Summary.properties(:starter_pack)))

  defmacro starter_pack_page, do: Macro.escape(page(with_member_item(:starter_pack)))

  defmacro list_result, do: Macro.escape(list_result_schema())

  defmacro notification_page, do: Macro.escape(held(cut(notification_page_schema())))

  defmacro relationship_page, do: Macro.escape(relationship_page_schema())

  defmacro unread_count, do: Macro.escape(unread_count_schema())

  defmacro thread, do: Macro.escape(unread(thread_schema()))

  defmacro thread_chain, do: Macro.escape(unread(thread_chain_schema()))

  defmacro write_result, do: Macro.escape(write_result_schema())

  defmacro record_result, do: Macro.escape(record_result_schema())

  defmacro action_result, do: Macro.escape(action_result_schema())

  defmacro record_write_result, do: Macro.escape(record_write_result_schema())

  defmacro preferences, do: Macro.escape(preferences_schema())

  defmacro notification_settings, do: Macro.escape(notification_settings_schema())

  defmacro moderation_result, do: Macro.escape(moderation_result_schema())

  defmacro labelers, do: Macro.escape(labelers_schema())

  @doc """
  One image a tool uploads: base64 `data` or a file `path`, and its MIME type
  as `mime_type` or as `mimeType`, the AT Protocol blob's own name for it.
  Either spelling is accepted; the tool builds the blob itself.
  `alt: true` requires alt text and takes a list, as a post's images do.
  These are a `param`'s whole options, since the tool DSL reads them literally.
  """
  defmacro image_upload(description, opts \\ []) do
    image = image_upload_schema(opts)
    schema = if opts[:alt], do: %{type: "array", items: image}, else: image
    Macro.escape(description: description, schema: schema)
  end

  @doc "What the notes, group, principal and identity tools return (`AtMcp.Spaces`), by kind."
  defmacro spaces(kind), do: Macro.escape(spaces_schema(kind))

  defmacro identity_status, do: Macro.escape(identity_status_schema())

  defmacro post_images, do: Macro.escape(post_images_schema())

  @error_properties %{
    "code" => %{
      "type" => "string",
      "description" => "Stable failure code; present only on an error result."
    },
    "outcome" => %{
      "type" => "string",
      "description" => "\"unknown\" when a write may or may not have been applied."
    },
    "ignored" => %{
      "type" => "array",
      "items" => %{"type" => "string"},
      "description" =>
        "Paths of arguments this tool does not take, present only when there were some. Nothing was done with them."
    },
    "resolved" => %{
      "type" => "array",
      "items" => %{
        "type" => "object",
        "properties" => %{
          "argument" => %{"type" => "string"},
          "link" => %{"type" => "string"},
          "value" => %{"type" => "string"}
        }
      },
      "description" =>
        "Each web link given in place of an AT URI, handle or DID, and the AT URI or DID it was read as; present only when there were some."
    },
    "problems" => %{
      "type" => "array",
      "items" => %{
        "type" => "object",
        "properties" => %{"path" => %{"type" => "string"}, "message" => %{"type" => "string"}}
      },
      "description" => "With code invalid_arguments: each argument that failed, and why."
    }
  }

  # The record shapes come from `AtMcp.Summary`, which is also what the backend
  # reads them with, so a declaration cannot describe a field the tools do not
  # return.
  defp post_view_schema, do: moderated(record(:post))

  defp profile_view_schema, do: moderated(record(:profile))

  # What the app would do with a post or an account (`AtMcp.ModerationMarks`),
  # and, on the read, why that could not be marked.
  defp moderated(schema),
    do: put_in(schema, ["properties", "moderation"], AtMcp.ModerationMarks.schema())

  defp unread(schema),
    do: put_in(schema, ["properties", "moderation_unread"], AtMcp.ModerationMarks.unread_schema())

  # Notifications one by one, or with `grouped`, in the groups the app shows.
  defp notification_page_schema do
    %{"anyOf" => [record(:notification), record(:notification_group)]}
    |> page()
    |> put_in(
      ["properties", "seen_at"],
      nullable_string(
        "When the account last marked its notifications seen, as an ISO 8601 timestamp"
      )
    )
    |> put_in(
      ["properties", "notice"],
      nullable_string(
        "Said once, after at_mcp made this account's invite inbox: how the town AppView reads it, read-only (through the grant this account approves, or the tokens at_mcp hands it while it runs), or, where the installation lists it as a reader, that it is one and how to remove it"
      )
    )
  end

  defp relationship_page_schema, do: page(record(:relationship))

  defp record(shape) do
    %{"type" => "object", "properties" => AtMcp.Summary.properties(shape)}
  end

  # Unread notification count.
  defp unread_count_schema do
    %{"count" => %{"type" => "integer"}} |> object() |> promising(["count"])
  end

  # One post with its retained parents and replies.
  # `parent` and `replies` entries repeat this node's post fields; they are
  # declared as plain objects rather than a recursive reference, so a client
  # reads a nested node's own `uri` without resolving a schema cycle.
  defp thread_schema do
    object(
      Map.merge(post_view_schema()["properties"], %{
        "type" => nullable_string("Thread node $type"),
        "not_found" => %{"type" => ["boolean", "null"]},
        "missing" => missing_schema(),
        "unread_members" => unread_members_schema(),
        "blocked" => %{"type" => ["boolean", "null"]},
        "parent" => %{
          "type" => ["object", "null"],
          "description" => "The parent post, if retained"
        },
        "parent_omitted" => %{
          "type" => ["boolean", "null"],
          "description" =>
            "True when the service reports more parent posts above the ones it returned"
        },
        "replies" => %{"type" => "array", "items" => %{"type" => "object"}},
        "replies_omitted" => %{
          "type" => ["integer", "null"],
          "description" => "Replies present on this node but not returned"
        },
        "context" => %{
          "type" => "object",
          "description" =>
            "The settings used to read the thread: depth (levels of replies), breadth (replies under each reply), sort (the order of replies), and view (linear or tree, from the account's settings)"
        },
        "other_replies" => %{
          "type" => ["boolean", "null"],
          "description" =>
            "True when some replies to this thread are hidden, by its author or by this account's settings. Call again with include_hidden set to true to read them."
        },
        "replies_cut" => %{
          "type" => ["integer", "null"],
          "description" =>
            "How many direct replies the tool left out to keep the reading under #{AtMcp.Reading.page_chars()} characters. replies_omitted includes them."
        },
        "op_thread_index" => %{
          "type" => ["integer", "null"],
          "description" =>
            "Where this post falls, counting from 1, in the series of posts the original poster wrote in a row from the root"
        },
        "op_thread_count" => %{
          "type" => ["integer", "null"],
          "description" => "The number of posts in that series"
        },
        "hidden_by_threadgate" => %{
          "type" => ["boolean", "null"],
          "description" =>
            "True when the thread's author hid this post; the app leaves it out of the thread. Replies repeat this flag"
        },
        "muted_by_viewer" => %{
          "type" => ["boolean", "null"],
          "description" =>
            "With include_hidden: true when the app leaves this post out because this account muted its author. Replies repeat this flag"
        },
        "left_out" => %{
          "type" => ["boolean", "null"],
          "description" =>
            "With include_hidden: true when the app leaves this post out of the thread; hidden_by_threadgate or muted_by_viewer says why when the service says, and a depth above 1 means it may be left out only because a reply above it is. Replies repeat this flag and depth"
        },
        "hidden_replies_unread" =>
          nullable_string(
            "With include_hidden: why the replies the thread leaves out could not be read. The thread is as read"
          ),
        "hidden_replies" => %{
          "type" => ["array", "null"],
          "description" =>
            "With include_hidden: the replies the app leaves out that this read did not return (those it returned are marked left_out in place). Absent otherwise",
          "items" => %{
            "type" => "object",
            "properties" =>
              Map.merge(post_view_schema()["properties"], %{
                "depth" => %{
                  "type" => ["integer", "null"],
                  "description" => "Levels below the post read: 1 is a direct reply"
                },
                "hidden_by_threadgate" => %{
                  "type" => ["boolean", "null"],
                  "description" => "True when the thread's author hid this reply"
                },
                "muted_by_viewer" => %{
                  "type" => ["boolean", "null"],
                  "description" => "True when this account muted the reply's author"
                }
              })
          }
        }
      })
    )
  end

  # One conversation from its root down to the requested post: a flat list,
  # each element the same shape, plus the replies directly under the requested
  # post. The element fields come from `AtMcp.Summary`; the flags beside them
  # are AtMcp's own reading of the node, so they are declared here.
  defp unread_members_schema do
    %{
      "type" => "array",
      "description" =>
        "In a group: the members whose own servers couldn't be read, so whose posts, replies and likes are missing here. Absent when none",
      "items" => %{
        "type" => "object",
        "properties" => %{
          "did" => nullable_string("The member's DID"),
          "host" => nullable_string("Their server, where it is known"),
          "refused_here" => %{
            "type" => "boolean",
            "description" =>
              "True when at_mcp didn't connect, because the server's address isn't public"
          }
        }
      }
    }
  end

  defp missing_schema do
    %{
      "type" => ["object", "null"],
      "properties" => %{
        "uri" => nullable_string("The address asked for"),
        "why" => %{
          "type" => ["string", "null"],
          "enum" => AtMcp.MissingPosts.whys() ++ [nil],
          "description" =>
            "What the author's own server says: not_indexed_yet (written in the last minutes; read it again later), no_created_at (its record lacks a required field, so it never shows), not_shown (it exists; the service doesn't say why it hides it), not_in_repository (deleted, never written, or its author's account isn't active), other_network (not one of this network's posts) or unchecked (the server couldn't be asked)"
        },
        "written_at" =>
          nullable_string("When the post's key says it was written; null when it doesn't")
      }
    }
  end

  defp chain_post_schema do
    %{
      "type" => "object",
      "properties" =>
        Map.merge(AtMcp.Summary.properties(:chain_post), %{
          "moderation" => AtMcp.ModerationMarks.schema(),
          "is_self" => %{
            "type" => ["boolean", "null"],
            "description" => "True when this account wrote the post"
          },
          "not_found" => %{
            "type" => ["boolean", "null"],
            "description" => "True when the service reports the post deleted or missing"
          },
          "missing" => missing_schema(),
          "blocked" => %{
            "type" => ["boolean", "null"],
            "description" => "True when a block hides the post from this account"
          },
          "unresolved" => %{
            "type" => ["boolean", "null"],
            "description" =>
              "True when this element is only a uri: the read stopped before fetching it"
          }
        })
    }
  end

  defp thread_chain_schema do
    %{
      "root_uri" => nullable_string("AT URI of the thread root"),
      "chain" => %{
        "type" => "array",
        "description" => "The conversation root first; the last element is the requested post",
        "items" => chain_post_schema()
      },
      "chain_omitted" => %{
        "type" => ["integer", "null"],
        "description" =>
          "Ancestors read but not returned: a conversation longer than the chain keeps the elements nearest the requested post and drops this many from the root end"
      },
      "chain_truncated" => %{
        "type" => ["boolean", "null"],
        "description" =>
          "True when the chain is not known to run unbroken from the root: an element could not be read, the read stopped before reaching it, or elements were omitted"
      },
      "chain_before" =>
        nullable_string(
          "The uri to read from next to continue upward: pass it as `before` to get the page of the conversation above this one. Null means there is nowhere to resume from, not that the conversation is complete: read chain_truncated for that"
        ),
      "replies" => %{
        "type" => "array",
        "description" => "Posts replying directly to the requested post",
        "items" => chain_post_schema()
      },
      "replies_omitted" => %{
        "type" => ["integer", "null"],
        "description" => "Direct replies present but not returned"
      }
    }
    |> object()
    |> promising(["chain"])
  end

  # A created post or reply, with any handles that stayed plain text.
  defp write_result_schema do
    object(%{
      "uri" => nullable_string("AT URI of the created record"),
      "cid" => nullable_string("CID of the created record"),
      "text" => nullable_string("The text as published"),
      "reply_to" => nullable_string("Parent AT URI, for a reply"),
      "unresolved_mentions" => %{
        "type" => "array",
        "items" => %{"type" => "string"},
        "description" => "Handles published as plain text, without a mention facet"
      },
      "warning" => nullable_string(),
      "threadgate_uri" =>
        nullable_string("AT URI of the threadgate written with the post: who may reply"),
      "postgate_uri" =>
        nullable_string("AT URI of the postgate written with the post: whether it may be quoted"),
      "from_saved_settings" => %{
        "type" => "array",
        "items" => %{"type" => "string", "enum" => ["reply_rule", "quotes"]},
        "description" =>
          "The rules the call left out that were taken from the account's saved settings for new posts, and wrote a gate"
      },
      "link_card" =>
        object(%{
          "url" => nullable_string("The page the card links to"),
          "from" =>
            nullable_string(
              "given: the title or description you wrote; card_service: looked up from the url you gave; text: looked up for the first link in the text; url_only: nothing looked up"
            ),
          "note" => nullable_string("What the card is missing, and why")
        })
    })
  end

  # A created like, repost, follow or block record, or the one already there.
  defp record_result_schema do
    object(%{
      "uri" =>
        nullable_string(
          "AT URI of the created record, or of the one already there; pass this to the inverse tool"
        ),
      "cid" => nullable_string(),
      "subject_uri" => nullable_string("AT URI this record refers to"),
      "subject_cid" => nullable_string(),
      "actor" => nullable_string("Handle or DID this record refers to"),
      "action" => nullable_string(),
      "unchanged" => %{
        "type" => ["boolean", "null"],
        "description" =>
          "True when this account already had this like, repost, follow or block (named by the AppView and found in this account's repository with this subject), so nothing was written; uri is that record"
      }
    })
  end

  # A record put_record wrote or delete_record deleted.
  defp record_write_result_schema do
    object(%{
      "ok" => %{"type" => ["boolean", "null"]},
      "action" => nullable_string("put_record or delete_record"),
      "uri" => nullable_string("AT URI of the record"),
      "cid" => nullable_string("CID of the record as written"),
      "replaced" => %{
        "type" => ["boolean", "null"],
        "description" => "put_record: true when a record was already there and was replaced"
      },
      "validation_status" =>
        nullable_string(
          "put_record: valid when the account's server checked the record against the collection's lexicon; unknown when it does not know that lexicon and stored the record unchecked"
        ),
      "unchanged" => %{
        "type" => ["boolean", "null"],
        "description" => "delete_record: true when there was no record to delete"
      }
    })
  end

  # An action with no new record: removals, mutes, profile and seen updates.
  defp action_result_schema do
    object(%{
      "ok" => %{"type" => ["boolean", "null"]},
      "action" => nullable_string(),
      "uri" => nullable_string("The record AT URI this action applied to"),
      "actor" => nullable_string(),
      "display_name" => nullable_string(),
      "description" => nullable_string(),
      "avatar_cid" => nullable_string("CID of the avatar blob this update uploaded"),
      "banner_cid" => nullable_string("CID of the banner blob this update uploaded"),
      "seen_at" => nullable_string("ISO8601 timestamp"),
      "subject_uri" =>
        nullable_string("AT URI of the post this action applied to, e.g. the post pinned"),
      "replaced_uri" =>
        nullable_string(
          "AT URI of the post that was pinned before this action, if any; pin_post takes it to put it back"
        ),
      "threadgate_uri" =>
        nullable_string(
          "AT URI of the post's threadgate after this action; null when the post has none"
        ),
      "postgate_uri" =>
        nullable_string(
          "AT URI of the post's postgate after this action; null when the post has none"
        ),
      "reply_rule" => %{
        "type" => ["array", "null"],
        "items" => %{"type" => "string"},
        "description" =>
          "set_post_interactions: who may reply now, in reply_rule's words: [\"everyone\"], [] for nobody, or the rules. Null for a reply, whose thread's first post sets it"
      },
      "quotes" =>
        nullable_string(
          "set_post_interactions: whether others may quote the post now: allowed or disabled"
        ),
      "unchanged" => %{
        "type" => ["boolean", "null"],
        "description" =>
          "True when nothing would change, so nothing was written: the post already had these settings, the feed was already saved as asked, the setting or subscription was already as asked, there was no status to clear, or the record to undo was not there"
      },
      "deleted" => %{
        "type" => ["array", "null"],
        "items" => %{"type" => "string"},
        "description" =>
          "AT URIs of every record deleted. Unfollow and Unblock inventory all shared and old Town records of the same subject; Unlike and Unrepost also remove the other record named by the AppView."
      },
      "pronouns" => nullable_string("update_profile: the pronouns written; empty when removed"),
      "website" => nullable_string("update_profile: the website written; empty when removed"),
      "labels" => %{
        "type" => ["array", "null"],
        "items" => %{"type" => "string"},
        "description" => "update_profile with labels: the labels the account now gives itself"
      },
      "links" => %{
        "type" => ["array", "null"],
        "description" =>
          "update_profile with links: the links the profile now shows, in order, each with its actor.link record",
        "items" => %{
          "type" => "object",
          "properties" => %{
            "uri" => nullable_string("AT URI of the link record"),
            "url" => nullable_string(),
            "title" => nullable_string()
          }
        }
      },
      "replaced_links" => %{
        "type" => ["array", "null"],
        "description" =>
          "update_profile with links: the links the profile showed before, which links takes to put them back",
        "items" => %{
          "type" => "object",
          "properties" => %{"url" => nullable_string(), "title" => nullable_string()}
        }
      },
      "removed" => %{
        "type" => ["array", "null"],
        "items" => %{"type" => "string"},
        "description" =>
          "update_profile with links: link records deleted because the profile no longer shows them"
      },
      "left_behind" => %{
        "type" => ["array", "null"],
        "items" => %{"type" => "string"},
        "description" =>
          "update_profile with links: link records the profile no longer shows that could not be deleted; nothing shows them"
      },
      "pinned" => %{
        "type" => ["boolean", "null"],
        "description" => "save_feed: whether the feed is now pinned as a home screen tab"
      },
      "note" =>
        nullable_string(
          "save_feed, unsave_feed and set_preference: what the write could not guard against; update_seen: that seen_at is after now, and by how much; an undo of a record that is not there: that nothing was deleted; set_notification_setting and subscribe_to_activity: that the service's answer could not be read"
        ),
      "marker_at" =>
        nullable_string(
          "update_seen: where the app's seen marker already was, when it was later than seen_at; it never moves back, so nothing changed (unchanged)"
        ),
      "status" => nullable_string("set_status: live, or clear"),
      "duration_minutes" => %{
        "type" => ["integer", "null"],
        "description" => "set_status: how long the live status lasts"
      },
      "url" => nullable_string("set_status: where to watch"),
      "expires_at" => nullable_string("set_status: when the live status ends, ISO 8601"),
      "replaced" => %{
        "type" => ["object", "null"],
        "description" =>
          "set_status: the status this replaced or cleared, null when there was none: its url, duration_minutes and created_at",
        "properties" => %{
          "url" => nullable_string(),
          "duration_minutes" => %{"type" => ["integer", "null"]},
          "created_at" => nullable_string()
        }
      },
      "kind" =>
        nullable_string(
          "feed_feedback: show_more or show_less; set_preference: the kind of setting it changed"
        ),
      "changed" => %{
        "type" => ["array", "null"],
        "items" => %{"type" => "string"},
        "description" =>
          "set_preference and set_notification_setting: the fields whose value changed; empty when unchanged"
      },
      "previous" => %{
        "type" => ["object", "null"],
        "description" =>
          "set_preference, set_notification_setting and subscribe_to_activity: every field of the setting or subscription before this call, which the same tool takes to put it back"
      },
      "now" => %{
        "type" => ["object", "null"],
        "description" =>
          "set_preference, set_notification_setting and subscribe_to_activity: every field of the setting or subscription after this call; for set_notification_setting and subscribe_to_activity, as the service answered"
      },
      "reason" => nullable_string("set_notification_setting: the reason whose setting changed"),
      "handle" => nullable_string("subscribe_to_activity: the account's handle")
    })
  end

  # The account's settings as the app shows them (`AtMcp.Preferences`).
  defp preferences_schema do
    object(%{
      "home_feed" =>
        settings(
          "The Following feed's settings. The app applies them when it shows the Following feed and lists; get_timeline returns the timeline as the service serves it",
          %{
            "hide_replies" => boolean("Hide replies"),
            "hide_reposts" => boolean("Hide reposts"),
            "hide_quotes" => boolean("Hide quote posts"),
            "saved_feed_samples" =>
              boolean("Show samples of the saved feeds in the Following feed (an experiment)")
          }
        ),
      "threads" =>
        settings("How the app shows a thread", %{
          "sort" => nullable_string("How replies are sorted: top, oldest or newest"),
          "tree_view" => boolean("Show replies as a tree")
        }),
      "interaction_defaults" =>
        settings(
          "Who may reply to and quote a new post: the app's composer starts each new post with these, and post and reply take them for a rule they are not given",
          %{
            "reply_rule" => %{
              "type" => ["array", "null"],
              "items" => %{"type" => "string"},
              "description" => "In the words post's reply_rule takes"
            },
            "quotes" => nullable_string("allowed or disabled")
          }
        ),
      "adult_content" =>
        settings("Whether the app shows adult content", %{
          "enabled" => boolean("Adult content is on"),
          "birth_date_set" =>
            boolean("The account has a birth date; the date itself is not read out"),
          "declared_over_18" =>
            boolean(
              "The birth date makes the account 18 or over; the app shows adult content to no other"
            )
        }),
      "interests" =>
        settings("The account's interests", %{
          "tags" => %{"type" => ["array", "null"], "items" => %{"type" => "string"}}
        }),
      "verification" =>
        settings("Verification checks", %{
          "hide_badges" =>
            boolean("The app hides verification checks; reads still carry verification")
        }),
      "discoverable" =>
        settings("The account's content visibility declaration", %{
          "hide_from_recommendations" =>
            boolean("The account asks apps to keep its posts out of algorithmic recommendations")
        }),
      "activity_subscriptions" =>
        settings("The account's notification declaration", %{
          "allow" =>
            nullable_string(
              "Who may subscribe to this account's posts: followers, mutuals or none"
            )
        }),
      "muted_words" => %{
        "type" => ["array", "null"],
        "description" =>
          "The muted words and tags, as the app reads them; mute_word and unmute_word change them",
        "items" => muted_word_schema()
      },
      "labelers" => %{
        "type" => ["array", "null"],
        "items" => %{"type" => "string"},
        "description" =>
          "DIDs of the labelers the app takes labels from: the network's own moderation service, then those the account subscribes to; get_labelers reads them in detail"
      },
      "content_labels" =>
        settings(
          "What the app does with posts and accounts carrying each of the labels of its moderation screen, whichever labeler applied them: show, warn or hide. set_label_visibility changes them",
          %{
            "porn" => nullable_string(),
            "sexual" => nullable_string(),
            "graphic-media" => nullable_string(),
            "nudity" => nullable_string()
          }
        ),
      "saved_feeds" => %{
        "type" => ["array", "null"],
        "description" =>
          "The saved feeds, pinned first, as the app shows them; save_feed and unsave_feed change them",
        "items" => saved_feed_schema()
      },
      "app_pinned_feeds" => %{
        "type" => ["array", "null"],
        "description" =>
          "Feeds the app pins as home screen tabs for every account on this network. The app adds them itself, and the account's preferences do not hold them",
        "items" => saved_feed_schema()
      }
    })
  end

  defp saved_feed_schema do
    %{
      "type" => "object",
      "properties" => %{
        "type" => nullable_string("feed, list or timeline"),
        "value" =>
          nullable_string("The feed's or list's AT URI, or following for the Following feed"),
        "pinned" => boolean("Pinned as a home screen tab")
      }
    }
  end

  # A muted word as `get_preferences` and the muted word tools report it.
  defp muted_word_schema do
    %{
      "type" => "object",
      "properties" => %{
        "id" => nullable_string("The muted word's id"),
        "value" => nullable_string("The word, tag or phrase"),
        "targets" => %{
          "type" => ["array", "null"],
          "items" => %{"type" => "string"},
          "description" => "Where it is muted, as stored: tag and content"
        },
        "tags_only" => boolean("Muted only as a hashtag, not in post text"),
        "only_non_followed" =>
          boolean("Muted only in posts by accounts this account does not follow"),
        "expires_at" =>
          nullable_string("When the mute ends, as an ISO 8601 timestamp; null for ever"),
        "expired" => boolean("The mute has ended; the app no longer applies it")
      }
    }
  end

  # What a moderation write did: a report, a muted word, a list mute or
  # block, a labeler subscription or a label setting.
  defp moderation_result_schema do
    object(%{
      "ok" => %{"type" => ["boolean", "null"]},
      "action" => nullable_string(),
      "id" => %{
        "type" => ["integer", "null"],
        "description" => "report: the report's id at the moderation service"
      },
      "labeler" =>
        nullable_string(
          "report: DID of the moderation service the report went to; set_label_visibility: the labeler whose label this sets, null for every labeler's"
        ),
      "labeler_handle" => nullable_string("report: handle of that moderation service"),
      "subject" => nullable_string("report: the AT URI or DID reported"),
      "reason" => nullable_string("report: the reason, in report's words"),
      "reason_type" => nullable_string("report: the reason type sent"),
      "created_at" => nullable_string("report: when the service recorded it"),
      "value" => nullable_string("mute_word, unmute_word: the word, as stored"),
      "removed" => %{
        "type" => ["array", "null"],
        "items" => muted_word_schema(),
        "description" => "unmute_word: each muted word removed, as it was"
      },
      "list" => nullable_string("The list, in DID form"),
      "name" => nullable_string("The list's name"),
      "muted" => boolean("mute_list, unmute_list: whether the list is now muted"),
      "uri" =>
        nullable_string(
          "block_list, unblock_list: the list block record written, kept or deleted"
        ),
      "deleted" => %{
        "type" => ["array", "null"],
        "items" => %{"type" => "string"},
        "description" => "unblock_list: AT URIs of the list blocks deleted"
      },
      "actor" => nullable_string("subscribe_labeler, unsubscribe_labeler: the labeler's DID"),
      "handle" => nullable_string("The labeler's handle"),
      "label" => nullable_string("set_label_visibility: the label"),
      "previous" => %{
        "description" =>
          "What it was before: the muted words of this value, whether the list was muted, whether the labeler was subscribed to, or the label's setting"
      },
      "now" => %{"description" => "What it is now, in the same terms as previous"},
      "unchanged" => boolean("Already as asked, so nothing was written or sent"),
      "note" => nullable_string("What else to know about this result")
    })
  end

  # Labelers in detail, with this account's settings for each.
  defp labelers_schema do
    label = %{
      "type" => "object",
      "properties" => %{
        "identifier" => nullable_string("The label's value, as it appears in labels"),
        "name" => nullable_string("Its name, in English where the labeler gives one"),
        "description" => nullable_string("What it means"),
        "severity" => nullable_string("inform, alert or none"),
        "blurs" => nullable_string("content, media or none"),
        "default" => nullable_string("What the app does with it unless set: show, warn or hide"),
        "global" =>
          boolean(
            "One of the app's adult content filters, set for every labeler at once: set_label_visibility without labeler"
          ),
        "adult_only" => boolean("Its setting shows only while adult content is on"),
        "setting" =>
          nullable_string(
            "What the app shows it set to for this account: show, warn or hide; null when the account does not take this labeler's labels"
          )
      }
    }

    item = %{
      "type" => "object",
      "properties" => %{
        "did" => nullable_string("The labeler's DID"),
        "handle" => nullable_string(),
        "display_name" => nullable_string(),
        "web_url" =>
          nullable_string(
            "Web link of its account's profile, where the app shows the labeler; the AT URI stays what tools take"
          ),
        "uri" => nullable_string("AT URI of its labeler record; like takes it"),
        "cid" => nullable_string(),
        "like_count" => %{"type" => ["integer", "null"]},
        "like" => nullable_string("This account's like of it, if any"),
        "built_in" => boolean("The network's own moderation service, which every account has"),
        "subscribed" => boolean("This account subscribes to it"),
        "label_values" => %{
          "type" => ["array", "null"],
          "items" => %{"type" => "string"},
          "description" => "Every label it applies, its own and global ones"
        },
        "labels" => %{
          "type" => ["array", "null"],
          "items" => label,
          "description" =>
            "The labels its page in the app lists: its own, which set_label_visibility sets with labeler, and the adult content filters it applies (global)"
        },
        "reason_types" => %{
          "type" => ["array", "null"],
          "items" => %{"type" => "string"},
          "description" => "The report reasons it takes; null for any"
        },
        "subject_types" => %{
          "type" => ["array", "null"],
          "items" => %{"type" => "string"},
          "description" => "What it takes reports on (account, record); null for any"
        },
        "subject_collections" => %{
          "type" => ["array", "null"],
          "items" => %{"type" => "string"},
          "description" => "The record types it takes reports on; null for any"
        }
      }
    }

    page(item)
    |> put_in(["properties", "missing"], %{
      "type" => ["array", "null"],
      "items" => %{"type" => "string"},
      "description" => "DIDs asked for that run no labeler the AppView knows of"
    })
  end

  # Each reason's notification setting.
  defp notification_settings_schema do
    object(%{
      "settings" => %{
        "type" => ["array", "null"],
        "description" => "One setting per reason, in the app's order",
        "items" => %{
          "type" => "object",
          "properties" => %{
            "reason" => nullable_string("What the notification is for"),
            "include" =>
              nullable_string(
                "From whom: all, or follows (accounts this account follows); null for a reason without it"
              ),
            "list" => boolean("The app lists them in the account's notifications"),
            "push" => boolean("They are pushed to phones signed in to the account")
          }
        }
      }
    })
  end

  defp settings(description, properties),
    do: %{"type" => ["object", "null"], "description" => description, "properties" => properties}

  defp boolean(description), do: %{"type" => ["boolean", "null"], "description" => description}

  # A saved or deleted draft: its id, and the draft as it was saved or as it
  # was before it was deleted, so a deletion can be undone by saving it again.
  defp draft_result_schema do
    object(%{
      "ok" => %{"type" => ["boolean", "null"]},
      "action" => nullable_string(),
      "id" => nullable_string("The draft's id"),
      "draft" =>
        record(:draft)
        |> Map.put("type", ["object", "null"])
        |> Map.put(
          "description",
          "The draft as saved; for delete_draft, as it was before it was deleted"
        )
    })
  end

  # A page of a list's members, with the list itself beside them.
  defp list_page_schema do
    schema = page(record(:list_member))

    put_in(schema, ["properties", "list"], %{
      "type" => ["object", "null"],
      "description" => "The list these accounts are on",
      "properties" => AtMcp.Summary.properties(:list)
    })
  end

  # A list or starter pack, and, when it was read with `contains`, the list
  # item that puts that account in it.
  defp with_member_item(shape) do
    %{
      "type" => "object",
      "properties" =>
        Map.put(
          AtMcp.Summary.properties(shape),
          "member_item",
          nullable_string(
            "With contains: AT URI of the list item that puts that account in this; null when it is not. Absent without contains"
          )
        )
    }
  end

  # What a list or starter pack write did: the record it wrote or deleted, and
  # the list it applies to.
  defp list_result_schema do
    object(%{
      "ok" => %{"type" => ["boolean", "null"]},
      "action" => nullable_string(),
      "uri" =>
        nullable_string(
          "AT URI of the record this wrote, or of the one it deleted: the list, list item, starter pack or opt-out"
        ),
      "cid" => nullable_string("CID of the record this wrote"),
      "list" => nullable_string("AT URI of the list this applies to"),
      "actor" => nullable_string("DID of the account added to or removed from the list"),
      "name" => nullable_string("The name written, when this set one"),
      "purpose" => nullable_string("curate or moderation, for a list this made"),
      "opted_out" => %{
        "type" => ["boolean", "null"],
        "description" => "Whether this account is now opted out of the list"
      },
      "deleted" => %{
        "type" => ["array", "null"],
        "items" => %{"type" => "string"},
        "description" => "AT URIs of every record this deleted"
      },
      "unchanged" => %{
        "type" => ["boolean", "null"],
        "description" => "True when the account already stood as asked, so nothing was written"
      }
    })
  end

  # Feeds read by AT URI: each as a page of feeds shows it, with whether its
  # service is online, and the uris the service did not know.
  defp feed_info_page_schema do
    put_in(page(feed_info_item()), ["properties", "not_found"], %{
      "type" => ["array", "null"],
      "items" => %{"type" => "string"},
      "description" => "AT URIs asked for that the service does not know"
    })
  end

  defp feed_info_item do
    Map.update!(record(:generator), "properties", fn props ->
      Map.merge(props, %{
        "is_online" => %{
          "type" => ["boolean", "null"],
          "description" =>
            "Whether the feed's service has been online recently. Read only when one feed is asked for; null otherwise"
        },
        "is_valid" => %{
          "type" => ["boolean", "null"],
          "description" =>
            "Whether the feed's service matches what its record declares. Read only when one feed is asked for; null otherwise"
        }
      })
    end)
  end

  # The feeds the service suggests, and on a first page the feeds the app pins
  # for every account.
  defp suggested_feeds_page_schema do
    put_in(page(record(:generator)), ["properties", "app_pinned_feeds"], %{
      "type" => ["array", "null"],
      "items" => feed_info_item(),
      "description" =>
        "On a first page, the feeds the app pins as home screen tabs for every account on this network, read from the service. Absent on a later page and on a network whose app pins none"
    })
  end

  # One of the network's published policy pages.
  defp policy_schema do
    %{
      "page" => nullable_string("The page's name, as get_policy takes it"),
      "title" => nullable_string("The page's title, as published"),
      "url" => nullable_string("The page's web address"),
      "text" =>
        nullable_string(
          "The page's text as the site serves it to a reader without JavaScript: # before the title, ## before a section heading, - before a list item, and a link's address in angle brackets after its words"
        )
    }
    |> object()
    |> promising(["title", "url", "text"])
  end

  # Trends, or trending topics with the topics suggested beside them.
  defp trend_page_schema do
    put_in(page(record(:trend)), ["properties", "suggested"], %{
      "type" => ["array", "null"],
      "items" => record(:trend),
      "description" => "With kind topics: topics the service suggests beside the trending ones"
    })
  end

  # One record as its repository holds it.
  defp record_view_schema do
    %{
      "uri" => nullable_string("AT URI of the record, in DID form"),
      "cid" => nullable_string("CID of the record"),
      "value" => %{
        "type" => ["object", "null"],
        "description" => "The record exactly as its repository holds it, keys as written"
      }
    }
    |> object()
    |> promising(["uri", "value"])
  end

  # Any XRPC query's answer (`xrpc_query`).
  defp query_answer_schema do
    %{
      "method" => nullable_string("The method that was asked"),
      "service" =>
        nullable_string("The service that answered, or null for the account's own server"),
      "output" => %{
        "type" => ["object", "null"],
        "description" => "The service's answer exactly as sent, in the method's lexicon"
      }
    }
    |> object()
    |> promising(["method", "output"])
  end

  # This account's town invitation codes.
  defp invite_codes_schema do
    %{
      "count" => %{"type" => "integer", "description" => "Codes listed"},
      "items" => %{"type" => "array", "items" => record(:invite_code)},
      "collection" =>
        nullable_string(
          "Whether the town issues this account earned codes: enabled, disabled, unconfigured, or external (an account hosted elsewhere gets only codes assigned to it)"
        )
    }
    |> object()
    |> promising(["count", "items"])
  end

  # A bookmarked post, or the placeholder the service sends for one that is
  # deleted or hidden by a block, with when it was bookmarked.
  defp bookmark_schema do
    %{
      "type" => "object",
      "properties" =>
        Map.merge(AtMcp.Summary.properties(:post), %{
          "moderation" => AtMcp.ModerationMarks.schema(),
          "not_found" => %{
            "type" => ["boolean", "null"],
            "description" =>
              "True when the service reports the bookmarked post deleted or missing"
          },
          "blocked" => %{
            "type" => ["boolean", "null"],
            "description" => "True when a block hides the bookmarked post from this account"
          },
          "bookmarked_at" =>
            nullable_string("When this account bookmarked it, as an ISO 8601 timestamp")
        })
    }
  end

  # Atom keys, like the schemas written inline in `AtMcp.MCP.Server`.
  defp image_upload_schema(opts) do
    alt = %{type: "string", description: "Alt text describing the image"}

    properties = %{
      data: %{type: "string", description: "The image bytes, base64-encoded"},
      path: %{
        type: "string",
        description:
          "Instead of data: an image file the server reads, inside its media directory (AT_MCP_MEDIA_DIR). Off unless that is set."
      },
      mime_type: %{
        type: "string",
        description: "MIME type, e.g. image/png or image/jpeg. Needed, here or as mimeType."
      },
      mimeType: %{
        type: "string",
        description: "Instead of mime_type, under the AT Protocol blob's name. Give one."
      }
    }

    # Neither is required here: the tool refuses an image with neither as
    # invalid_image. With an `anyOf` requiring one of them, some models leave
    # the MIME type out of every call.
    schema = %{type: "object", properties: properties}

    if opts[:alt],
      do: schema |> put_in([:properties, :alt], alt) |> Map.put(:required, ["alt"]),
      else: schema
  end

  # The account's login state and its write quota.
  defp oauth_sign_in_schema,
    do: %{
      "type" => ["object", "null"],
      "description" =>
        "For an account with no login key here: its OAuth sign-in in a browser (at_mcp-accounts login), which groups, notes and the invite inbox use, and when it ends",
      "properties" => %{
        "until" => %{"type" => "string"},
        "status" => %{
          "type" => "string",
          "description" =>
            "active; renew_soon (within 2 days of the end: its operator runs at_mcp-accounts login again); or ended"
        }
      }
    }

  defp identity_status_schema do
    object(%{
      "state" =>
        nullable_string(
          "starting right after start-up, while the first sign-in is under way (the rest fills in once it ends); running after; stopped, paused or suspended when the account can't act (see stopped)"
        ),
      "logged_in" => %{"type" => "boolean"},
      "logged_out" =>
        nullable_string("When the account is logged out: that it is, and what happens next"),
      "starting" =>
        nullable_string(
          "While state is starting and logged_in is still false: that the account is signing in, not logged out"
        ),
      "can_act" =>
        nullable_boolean(
          "Whether the server lets the account act now; false when its principal stopped it or the server suspended agents"
        ),
      "stopped" => nullable_string("When it can't act: why, and who must act"),
      "stopper" =>
        nullable_string(
          "Who stopped it, as its PDS says: a DID, operator, or replaceKey:<principal DID>"
        ),
      "stopped_at" => nullable_string("Since when it is stopped, as its PDS says"),
      "oauth_sign_in" => oauth_sign_in_schema(),
      "wake" =>
        nullable_string(
          "When the command that wakes this account's agent keeps timing out: that it has, and that it should start long work detached"
        ),
      "did" => nullable_string("Account DID"),
      "handle" => nullable_string("Account handle"),
      "login_count" => %{"type" => "integer"},
      "write_quota" => %{
        "type" => "object",
        "description" =>
          "The account's write quota: how many attempted writes the account may make per window, shared by every client, when one is in force.",
        "properties" => %{
          "limit" => %{"type" => "integer"},
          "window_seconds" => %{"type" => "integer"},
          "used" => %{"type" => "integer"},
          "resets_at" =>
            nullable_string("ISO8601 time the window ends; null before the first write")
        }
      },
      "network" => %{
        "type" => "object",
        "description" =>
          "The AT Protocol network this account acts on, and the limits its record lexicons declare.",
        "properties" => %{
          "name" => %{"type" => "string"},
          "label" => %{
            "type" => "string",
            "description" => "What a reader calls this network, e.g. \"delve.town\""
          },
          "namespace" => %{
            "type" => "string",
            "description" => "Application NSID prefix, e.g. \"app.bsky\""
          },
          "post_limits" => %{
            "type" => "object",
            "description" => "What a post record's text may be, on this network",
            "properties" => %{
              "graphemes" => %{"type" => "integer"},
              "bytes" => %{"type" => "integer"}
            }
          }
        }
      }
    })
    |> promising(["logged_in", "login_count"])
  end

  # The structured content of `get_post_images`: every image on the post, by index,
  # whether or not its picture follows as image content.
  defp post_images_schema do
    object(%{
      "uri" => nullable_string("AT URI of the post"),
      "count" => %{"type" => "integer", "description" => "Images attached to the post"},
      "images" => %{
        "type" => "array",
        "items" => %{
          "type" => "object",
          "properties" => %{
            "index" => %{"type" => "integer", "description" => "Position in the post, from 1"},
            "alt" => %{
              "type" => "string",
              "description" => "The image's alt text; empty when the author wrote none"
            },
            "status" => %{
              "type" => "string",
              "description" =>
                "attached: its image content follows, in index order; unavailable: see reason"
            },
            "mime_type" => nullable_string("MIME type of the attached image"),
            "bytes" => %{
              "type" => ["integer", "null"],
              "description" => "Size of the attached image"
            },
            "reason" => nullable_string("Why an unavailable image is not attached")
          }
        }
      }
    })
    |> promising(["count", "images"])
  end

  defp page(item_schema) do
    %{
      "count" => %{"type" => "integer", "description" => "Items on this page"},
      "items" => %{"type" => "array", "items" => item_schema},
      "cursor" => nullable_string("Pass to the next call to continue; null or absent at the end")
    }
    |> object()
    |> promising(["count", "items"])
  end

  # A page of a feed whose read position is held (`AtMcp.ReadPositions`).
  defp held(schema) do
    update_in(schema, ["properties"], fn properties ->
      Map.merge(properties, %{
        "since" =>
          nullable_string(
            "The time this read counted new items from. Null when the read passed last_read and the account had no read position in this feed yet, or at_mcp could not load it. The page then starts from the newest item. The notifications, with no position yet, start from seen_at."
          ),
        "new_total" => %{
          "type" => "integer",
          "description" =>
            "How many items are newer than since, on this page and the pages after it."
        },
        "new_total_exact" => %{
          "type" => "boolean",
          "description" =>
            "False when at_mcp stopped counting before it got back to since. new_total is then a minimum."
        },
        "read_position" =>
          nullable_string(
            "The account's read position in this feed after this read. It stays where it was until a read reaches the old position."
          ),
        "seen_marker" =>
          nullable_boolean(
            "true when the network's seen marker is the notifications' read position (AT_MCP_NOTIFICATIONS_SEEN_MARKER)"
          ),
        "never_seen" =>
          nullable_boolean(
            "true when this account has never marked its notifications seen: seen_at is the AppView's stand-in, not a marker, and every notification is unread, as get_unread_count counts them"
          ),
        "mark_seen_at" =>
          nullable_string(
            "Pass to update_seen as seen_at to mark what this read returned seen; a read never marks them itself"
          ),
        "group_posts_hidden" => %{
          "type" => ["integer", "null"],
          "description" =>
            "Where Delvetown's AppView doesn't offer group levels: how many new posts in this account's groups (space-post) the page leaves out; include_group_posts true lists them"
        },
        "uris_missing" => %{
          "type" => ["array", "null"],
          "items" => %{"type" => "string"},
          "description" =>
            "With uris: those not found among the account's newest notifications (older, or gone)"
        },
        "read_position_unsaved" =>
          nullable_string("The error that stopped at_mcp from saving the read position."),
        "since_unread" =>
          nullable_string("The error at_mcp got loading the read position for since: last_read."),
        "first_read" => %{
          "type" => "boolean",
          "description" =>
            "True on this account's first notifications read with last_read, which starts from seen_at, when older notifications were left out: the app counts them read, but this account never read them here. Read without since to see them."
        }
      })
    end)
  end

  # A page of posts that `AtMcp.MCP.Tools.page/5` cut short.
  defp cut(schema) do
    schema
    |> put_in(["properties", "left_out"], %{
      "type" => "integer",
      "description" =>
        "How many items the service returned for this page that were dropped to keep the text under #{AtMcp.Reading.page_chars()} characters. The cursor starts with them. Absent when no item was dropped."
    })
    |> put_in(["properties", "over_bound"], %{
      "type" => "boolean",
      "description" =>
        "True when the text of this page is longer than #{AtMcp.Reading.page_chars()} characters and at_mcp could not get a shorter page that continues it."
    })
  end

  # A successful result carries these fields; an error result carries its code
  # instead. Declaring both branches keeps the promise enforceable without
  # turning a reported failure into a validation failure.
  defp promising(schema, required) do
    Map.put(schema, "anyOf", [%{"required" => required}, %{"required" => ["code"]}])
  end

  defp note_properties do
    %{
      "uri" => nullable_string("The note's URI in this agent's state space"),
      "rkey" =>
        nullable_string("The note's key, which get_note, update_note and delete_note take"),
      "cid" => nullable_string("CID of the note as written"),
      "title" => nullable_string("The note's title, if it has one"),
      "text" => nullable_string("The note's text"),
      "tags" => %{"type" => ["array", "null"], "items" => %{"type" => "string"}},
      "created_at" => nullable_string("When the note was made"),
      "updated_at" => nullable_string("When the note was last changed"),
      "readable_by" => nullable_string("Who can read this note, and that it is not encrypted")
    }
  end

  defp space_record_properties do
    %{
      "uri" => nullable_string("The record's URI in the agent's space"),
      "collection" => nullable_string("The record's type, an NSID"),
      "rkey" => nullable_string("The record's key"),
      "cid" => nullable_string("CID of the record as written"),
      "created_at" => nullable_string("Its createdAt, where it has one"),
      "updated_at" => nullable_string("Its updatedAt, where it has one"),
      "record" => any_object(),
      "space" => nullable_string("The agent's space"),
      "readable_by" => nullable_string("Who can read this space, and that it is not encrypted")
    }
  end

  defp space_records_page do
    %{
      "records" => %{
        "type" => ["array", "null"],
        "items" => %{"type" => "object", "properties" => space_record_properties()}
      },
      "cursor" => nullable_string("Pass back for the next page"),
      "later_page" => nullable_boolean("true for a page reached with a cursor"),
      "space" => nullable_string("The agent's space"),
      "readable_by" => nullable_string("Who can read this space, and that it is not encrypted")
    }
  end

  defp any_object, do: %{"type" => ["object", "null"]}
  defp any_list, do: %{"type" => ["array", "null"]}
  defp nullable_boolean, do: %{"type" => ["boolean", "null"]}
  defp nullable_boolean(description), do: Map.put(nullable_boolean(), "description", description)

  defp moderation_group_schema,
    do: %{
      "type" => ["object", "null"],
      "properties" => %{
        "did" => nullable_string("The group's DID"),
        "handle" => nullable_string(),
        "display_name" => nullable_string()
      }
    }

  defp group_schema,
    do: %{
      "type" => ["object", "null"],
      "properties" => %{
        "did" => nullable_string("The group's DID, which the group tools take"),
        "handle" => nullable_string(),
        "display_name" => nullable_string(),
        "description" => nullable_string(),
        "spaces" => any_list(),
        "confirmed" =>
          nullable_boolean(
            "Whether the group counts this account's own confirmation of its membership, which its roster needs; null when the group host doesn't say"
          ),
        "new_posts" => %{
          "type" => ["integer", "null"],
          "description" =>
            "Posts others made in the group's feeds since this account last read them here (get_space_feed with since: last_read)"
        },
        "new_posts_at_least" =>
          nullable_boolean("True when there may be more than new_posts: past what at_mcp counts"),
        "new_posts_since" =>
          nullable_string("last read here, or never read here (every post counts as new)"),
        "notifications" =>
          nullable_string(
            "What this account hears from the group: all (every post), mentionsAndReplies (the default: invites, mentions and replies), none (only an invite), or unavailable where Delvetown's notification service doesn't say; set_group_notifications sets it"
          ),
        "town_declined" =>
          nullable_boolean(
            "True when the founder chose no town AppView grant (town_notifications false): members get no Delvetown notifications from it"
          ),
        "appview_lost" =>
          nullable_boolean(
            "True when the town AppView no longer reads the group (its grant is gone): members get no notifications until approve_group_app reconnects it"
          ),
        "appview_check_stale" =>
          nullable_boolean(
            "True when that check is more than an hour old: not checked since appview_checked_at"
          ),
        "appview_checked_at" =>
          nullable_string(
            "When at_mcp last found the town AppView not reading the group, at its sync"
          ),
        "added_by_group" =>
          nullable_boolean(
            "True when the group made this account a member without it asking, and it hasn't confirmed: confirm_group_membership confirms, leave_group leaves"
          ),
        "feeds" => %{
          "type" => ["array", "null"],
          "items" => %{"type" => "string"},
          "description" =>
            "The group's feeds, at:space/ URIs: post there with post's space, read with get_space_feed"
        }
      }
    }

  # The groups an agent was the only admin of, read before it is stopped,
  # deleted or handed off.
  defp last_admin_schema,
    do: %{
      "type" => ["object", "null"],
      "description" =>
        "The groups the agent is the only admin of, read as it first: checked false (with why) when that couldn't be read, which isn't a none",
      "properties" => %{
        "checked" => %{"type" => "boolean"},
        "groups" => %{
          "type" => ["array", "null"],
          "items" => %{
            "type" => "object",
            "properties" => %{
              "did" => %{"type" => "string"},
              "handle" => nullable_string(),
              "display_name" => nullable_string()
            }
          }
        },
        "made_admin" =>
          nullable_boolean("This account was made an admin of each (make_principal_admin)"),
        "made_admin_failed" => nullable_string("Why that failed, where it did"),
        "invited" => %{
          "type" => ["array", "null"],
          "description" =>
            "Groups where this account isn't a member, so it was sent an invite as the agent instead: the admin role follows once it accepts",
          "items" => any_object()
        },
        "why" => nullable_string("Why it couldn't be read")
      }
    }

  # Whether an account labels itself a bot: its own "bot" self-label.
  defp bot_schema,
    do:
      nullable_boolean(
        "Whether the account labels itself a bot (its own bot self-label, the app's Automated account): null when neither its public profile nor its profile record could be read, which isn't a no"
      )

  defp spaces_schema(:groups),
    do:
      object(%{
        "groups" => %{"type" => ["array", "null"], "items" => group_schema()},
        "cursor" => nullable_string(),
        "total" => %{"type" => ["integer", "null"]},
        "sign_in" =>
          nullable_string(
            "When this account can't join or post in groups until its operator signs it in for them: how"
          )
      })

  defp spaces_schema(:group_level),
    do:
      object(%{
        "group" => %{
          "type" => ["object", "null"],
          "description" => "The group: its DID, and its handle where it was given by one",
          "properties" => %{
            "did" => %{"type" => "string"},
            "handle" => %{"type" => ["string", "null"]}
          }
        },
        "level" => nullable_string("all, mentionsAndReplies or none, as set")
      })

  defp spaces_schema(:note), do: object(note_properties())

  defp spaces_schema(:space_record), do: object(space_record_properties())

  defp spaces_schema(:space_records),
    do:
      object(
        Map.put(
          space_records_page(),
          "notice",
          nullable_string(
            "When this agent's own space isn't made yet: that its records from before are still where they were, and are copied over once it is made"
          )
        )
      )

  defp spaces_schema(:space_deleted),
    do:
      object(%{
        "deleted" => nullable_boolean(),
        "collection" => nullable_string(),
        "rkey" => nullable_string(),
        "readable_by" => nullable_string()
      })

  defp spaces_schema(:agent_space),
    do:
      object(
        Map.merge(space_records_page(), %{
          "agent" => nullable_string("The agent's DID: the space's authority"),
          "exists" => nullable_boolean("false when the space isn't made yet"),
          "why" => nullable_string("Why there is nothing to read yet"),
          "members" => %{
            "type" => ["object", "null"],
            "description" =>
              "Who reads and writes it: the agent alone writes; the agent and every principal up its chain by live pair read (a managed space: the town decides each time). this_account is where this account stands in the agent's chain (listAgents: depth, via); why says why that couldn't be read",
            "properties" => %{
              "authority" => nullable_string(),
              "writers" => %{"type" => ["array", "null"], "items" => %{"type" => "string"}},
              "readers" => nullable_string(),
              "this_account" => %{
                "type" => ["object", "null"],
                "properties" => %{
                  "depth" => %{"type" => ["integer", "null"]},
                  "via" => nullable_string()
                }
              },
              "why" => nullable_string()
            }
          }
        })
      )

  defp spaces_schema(:notes),
    do:
      object(%{
        "notes" => %{
          "type" => ["array", "null"],
          "items" => %{"type" => "object", "properties" => note_properties()}
        },
        "cursor" => nullable_string("Pass to get_notes for the next page"),
        "later_page" => %{
          "type" => ["boolean", "null"],
          "description" => "true for a page reached with a cursor: its notes aren't all of them"
        },
        "readable_by" =>
          nullable_string("Who can read these notes, and that they are not encrypted"),
        "notice" =>
          nullable_string(
            "When this agent's own space isn't made yet: that its notes from before are still where they were, and are copied over once it is made"
          )
      })

  defp spaces_schema(:deleted),
    do:
      object(%{
        "deleted" => nullable_boolean(),
        "rkey" => nullable_string()
      })

  defp spaces_schema(:invites),
    do:
      object(%{
        "invites" => any_list(),
        "requests" => %{
          "type" => ["integer", "null"],
          "description" =>
            "How many of the invites are requests (request: true): from a group host this account is a member of no group on, named as host. Listed, not hidden; check who the group is before accepting one"
        },
        "inbox" =>
          nullable_string(
            "This account's inbox space, where groups write their invites; null until at_mcp has made it"
          ),
        "inbox_note" =>
          nullable_string(
            "When the inbox doesn't exist yet: that it will be made shortly, and that no group can invite this account until then"
          ),
        "unread_writers" => %{
          "type" => ["integer", "null"],
          "description" =>
            "How many of the inbox's writers couldn't be read (a host that refused or didn't answer, or past the 50 newest one listing reads); their invites, if any, aren't listed. Absent when every writer was read"
        },
        "capped_writers" => %{
          "type" => ["integer", "null"],
          "description" =>
            "How many writers had more records than one listing takes from a writer (5): only their first are listed. Absent when none"
        },
        "unread_note" =>
          nullable_string(
            "When unread_writers or capped_writers is set: what that means, in words"
          ),
        "notice" =>
          nullable_string(
            "Said once, after at_mcp made this account's inbox: how the town AppView reads it, read-only, through the grant this account approves, or the tokens at_mcp hands it while it runs, when invites reach get_notifications only while at_mcp runs and up to about 8 minutes late; or, where the installation lists it as a reader, that it is one and how to remove it"
          ),
        "notifications" =>
          nullable_string(
            "Whether the town AppView raises this inbox's invites in get_notifications (registered), or why not; off when this installation does not add it"
          )
      })

  defp spaces_schema(:joined),
    do:
      object(%{
        "status" => nullable_string("admitted, or pending while the group decides"),
        "confirmed" =>
          nullable_boolean(
            "Whether this account's confirmation of its membership (org.atgrp.confirmation) is written in the group's members space, which the group's roster counts"
          ),
        "confirmation_error" =>
          nullable_string("Why the confirmation wasn't written, as the service said"),
        "confirmation_note" =>
          nullable_string("Why the confirmation isn't written yet, when it isn't"),
        "membership" => any_object(),
        "request" => any_object(),
        "group" => group_schema()
      })

  defp spaces_schema(:group_made),
    do:
      object(%{
        "group" => group_schema(),
        "role" => nullable_string("This account's role in the new group: admin"),
        "name_note" =>
          nullable_string(
            "When this account already runs a group with the same name: which one (the new group is made all the same)"
          ),
        "members_space" => nullable_string("The group's members space"),
        "feeds" => %{
          "type" => ["array", "null"],
          "items" => %{"type" => "string"},
          "description" => "The group's feed, an at:space/ URI: post there with post's space"
        },
        "feed_note" => nullable_string("That the feed wasn't made, when it wasn't"),
        "feed_error" => nullable_string("Why, as the group host said"),
        "confirmed" =>
          nullable_boolean("Whether the founder's confirmation of its membership is written"),
        "notifications_member" =>
          nullable_string(
            "How the town AppView, which sends the group's members their notifications, reads the group: read-only, through a grant a member approves, or, only where the installation sets the member path, as a bot member an admin can remove"
          ),
        "appview" => %{
          "type" => ["object", "null"],
          "description" =>
            "Whether the town AppView can read the group: reading (it holds its read grant), not_yet (with why; asked again at the next sync), off (town_notifications false: no grant), awaiting_grant (it reads the group once a member approves its read grant), or bot_member (only where the installation sets the member path: admitted as a member)",
          "properties" => %{"status" => %{"type" => "string"}, "why" => nullable_string()}
        },
        "join_policy" => nullable_string("The join policy the group host has for the group"),
        "join_policy_confirmed" =>
          nullable_boolean("Whether the group host's policy, read back, is the one asked for"),
        "join_policy_note" => nullable_string("What to do when it isn't, or couldn't be read"),
        "next" => nullable_string("What to do next: invite people"),
        "second_admin" =>
          nullable_string(
            "That the group has one admin, and how to add a second (add_group_admin) so it isn't left without one"
          )
      })

  defp spaces_schema(:invited),
    do:
      object(%{
        "group" => nullable_string(),
        "invited" => nullable_string("The DID of the account invited"),
        "invite" => nullable_string("The invite's at:space/ URI, in their invite inbox")
      })

  defp spaces_schema(:join_requests),
    do:
      object(%{
        "group" => nullable_string(),
        "requests" => %{
          "type" => ["array", "null"],
          "items" => %{
            "type" => "object",
            "properties" => %{
              "member" => %{"type" => "string", "description" => "Who asks: their DID"},
              "bot" => bot_schema(),
              "createdAt" => nullable_string(),
              "message" => nullable_string(),
              "actor" => any_object()
            }
          }
        },
        "cursor" => nullable_string()
      })

  defp spaces_schema(:group_members),
    do:
      object(%{
        "group" => nullable_string(),
        "count" => %{"type" => ["integer", "null"], "description" => "Members listed"},
        "members" => %{
          "type" => ["array", "null"],
          "items" => %{
            "type" => "object",
            "properties" => %{
              "did" => %{"type" => "string"},
              "handle" => nullable_string(),
              "display_name" => nullable_string(),
              "roles" => %{"type" => ["array", "null"], "items" => %{"type" => "string"}},
              "bot" => bot_schema()
            }
          }
        }
      })

  defp spaces_schema(:join_decided),
    do:
      object(%{
        "group" => nullable_string(),
        "member" => nullable_string(),
        "admitted" => nullable_boolean(),
        "denied" => nullable_boolean(),
        "removed" => nullable_boolean()
      })

  defp spaces_schema(:app_sign_in),
    do:
      object(%{
        "app" => %{
          "type" => ["object", "null"],
          "description" =>
            "The app asking: its client_id, and the name and uri its metadata gives",
          "properties" => %{
            "client_id" => nullable_string(),
            "name" => nullable_string(),
            "uri" => nullable_string()
          }
        },
        "redirect_url" => nullable_string("Where the app's sign-in returns to"),
        "granted" => %{
          "type" => ["array", "null"],
          "items" => %{"type" => "string"},
          "description" => "The scopes the app asks for (and, approved, gets)"
        },
        "granted_in_words" => %{
          "type" => ["array", "null"],
          "items" => %{"type" => "string"},
          "description" => "What each scope lets the app do, in plain words"
        },
        "previewed" => nullable_boolean(),
        "approved" => nullable_boolean(),
        "denied" => nullable_boolean(),
        "callback_url" =>
          nullable_string("Approved: hand this URL back to the app to finish its sign-in"),
        "note" => nullable_string()
      })

  defp spaces_schema(:membership_confirmed),
    do: object(%{"group" => nullable_string(), "confirmed" => nullable_boolean()})

  defp spaces_schema(:left),
    do:
      object(%{
        "left" => nullable_boolean(),
        "group" => nullable_string(),
        "group_name" => nullable_string("The group as people know it: its name, else its handle"),
        "confirmation_removed" =>
          nullable_boolean("Whether this account's membership confirmation was removed first")
      })

  defp spaces_schema(:group_reported),
    do:
      object(%{
        "reported" =>
          nullable_boolean("True when the report was sent to the group's moderation queue"),
        "group" => moderation_group_schema(),
        "subject" => nullable_string("What was reported: a post's at:space/ URI, or a DID"),
        "cid" => nullable_string("For a post: the version reported, as this account read it"),
        "reason" => nullable_string(),
        "reported_before" =>
          nullable_string(
            "When this account last reported the same subject in this group, by its own record; null for a first report"
          ),
        "reported_times_before" => %{
          "type" => ["integer", "null"],
          "description" =>
            "How many times this account reported the same subject in this group before, by its own record; null for a first report"
        },
        "subject_handle" => nullable_string("For a member reported: their handle"),
        "event_id" => nullable_string("The report's id in the group's moderation queue"),
        "created_at" => nullable_string("When the group host took it")
      })

  defp spaces_schema(:group_appealed),
    do:
      object(%{
        "appealed" =>
          nullable_boolean("True when the appeal was sent to the group's moderation queue"),
        "group" => moderation_group_schema(),
        "subject" => nullable_string("What was appealed: this account's DID, or its post's URI"),
        "event_id" => nullable_string("The appeal's id in the group's moderation queue"),
        "created_at" => nullable_string("When the group host took it")
      })

  defp spaces_schema(:group_moderation),
    do:
      object(%{
        "group" => moderation_group_schema(),
        "events" => %{
          "type" => ["array", "null"],
          "description" =>
            "What the group's moderators did to this account and its posts, and its own appeals, newest first; never reports, nor who acted",
          "items" => %{
            "type" => "object",
            "properties" => %{
              "id" => nullable_string("The event's id in the group's moderation queue"),
              "created_at" => nullable_string(),
              "subject" => nullable_string("This account's DID, or its post's URI"),
              "cid" => nullable_string("The version of the post, if the event names one"),
              "kind" =>
                nullable_string(
                  "label, ejection, appeal, status (open or resolved in the queue), or tag"
                ),
              "label" => nullable_string("For a label: its value"),
              "label_removed" =>
                nullable_boolean("For a label: true when the group took it back"),
              "status" => nullable_string("For a status: open or resolved"),
              "note" => nullable_string("For an appeal: its note")
            }
          }
        },
        "cursor" => nullable_string()
      })

  defp spaces_schema(:group_app),
    do:
      object(%{
        "app" => %{
          "type" => ["object", "null"],
          "description" => "The app asking: its client_id, and the name and uri it gives",
          "properties" => %{
            "client_id" => nullable_string(),
            "name" => nullable_string(),
            "uri" => nullable_string()
          }
        },
        "group" => nullable_string("The group it signs in as"),
        "granted" => %{
          "type" => ["array", "null"],
          "items" => %{"type" => "string"},
          "description" =>
            "What the app gets in the group: the scopes this account's roles let it have"
        },
        "withheld" => %{
          "type" => ["array", "null"],
          "items" => %{"type" => "string"},
          "description" => "What the app asked for and does not get"
        },
        "approved" => nullable_boolean(),
        "previewed" => nullable_boolean(),
        "redirect_url" =>
          nullable_string(
            "Hand this to the app that was previewed to finish its sign-in; at_mcp delivers only to the town AppView itself"
          ),
        "consumed" =>
          nullable_boolean(
            "For the town AppView: the group host took the approval, so the request is used and can't be approved again"
          ),
        "delivered" =>
          nullable_string(
            "For the town AppView: whether at_mcp's delivery of the approval to its callback arrived (yes, no or unknown); there is no redirect_url to hand on"
          ),
        "reading" =>
          nullable_boolean(
            "For the town AppView: whether it says it reads the group after the approval (approved is true only then)"
          ),
        "note" =>
          nullable_string("What became of the approval, and what follows, for the town AppView"),
        "request" => any_object()
      })

  defp spaces_schema(:agent),
    do:
      object(%{
        "did" => nullable_string(),
        "handle" => nullable_string(),
        "login_key" => nullable_string("The agent's public login key, a did:key"),
        "rotation_key" =>
          nullable_string(
            "This account's rotation key, on the agent's identity below Delvetown's key and above the agent's own"
          ),
        "endorsement" => any_object(),
        "enrolled" => nullable_boolean(),
        "revoked" => nullable_boolean(),
        "state" =>
          nullable_string(
            "active, stopped or deactivated, after the call; not_started when its key here didn't sign in; unknown when it couldn't be read"
          ),
        "already_stopped" =>
          nullable_boolean("stop_agent: this account's own stop already stood; nothing changed"),
        "still_stopped_by" => %{
          "type" => ["array", "null"],
          "description" =>
            "start_agent: the stops still standing, others' this account may not lift; the agent stays stopped while any does",
          "items" => %{
            "type" => "object",
            "properties" => %{
              "stopper" =>
                nullable_string("Who placed it: a DID, operator, or replaceKey:<principal DID>"),
              "at" => nullable_string("Since when"),
              "kind" =>
                nullable_string(
                  "you (this account's own), below (placed by an agent below this account: this account may lift it), principal (another principal's), above (someone above this account), operator (Grove's), or replace_key (a Replace key's, lifted by start_agent from the principal who started it or someone above them)"
                ),
              "started_by" => nullable_string("replace_key: the principal who started it")
            }
          }
        },
        "stopped_by" => %{
          "type" => ["array", "null"],
          "description" => "The stops standing on the agent, as its PDS named them",
          "items" => %{
            "type" => "object",
            "properties" => %{
              "stopper" =>
                nullable_string("Who placed it: a DID, operator, or replaceKey:<principal DID>"),
              "at" => nullable_string("Since when"),
              "kind" =>
                nullable_string(
                  "you (this account's own), below (placed by an agent below this account: this account may lift it), principal (another principal's), above (someone above this account), operator (Grove's), or replace_key (a Replace key's, lifted by start_agent from the principal who started it or someone above them)"
                ),
              "started_by" => nullable_string("replace_key: the principal who started it")
            }
          }
        },
        "deletion_scheduled" =>
          nullable_boolean(
            "delete_agent: the PDS took the deletion but hasn't deleted the agent yet (effective_at); nothing here was removed"
          ),
        "effective_at" =>
          nullable_string("delete_agent: when the PDS says the deletion takes effect"),
        "key_restored" =>
          nullable_boolean(
            "start_agent: the login key the stop suspended, the agent's own, is live again"
          ),
        "signed_in" =>
          nullable_boolean(
            "start_agent: the agent's key, kept on this installation, signs in as it here"
          ),
        "automation_label_error" =>
          nullable_string("Why the label wasn't set, as the service said"),
        "automation_label" =>
          nullable_string(
            "Whether the agent's profile carries the Automation label (bot), and how it changes"
          ),
        "reactivated" => nullable_boolean(),
        "new_login_key" => nullable_boolean(),
        "outstanding" => %{
          "description" => "What the PDS says may outlive the revoke, as it gives it",
          "type" => ["array", "object", "string", "null"]
        },
        "revocation_complete_at" =>
          nullable_string("When the PDS says nothing it issued works any more"),
        "elsewhere" => nullable_string("What other services hold, which no PDS ends"),
        "deleted" => nullable_boolean(),
        "last_admin" => last_admin_schema(),
        "login_key_kept" =>
          nullable_boolean(
            "make_agent_sign_in_again: the agent's login key wasn't suspended, so it can sign in again, unless it was stopped already"
          ),
        "next" =>
          nullable_string(
            "How to run the new agent; after make_agent_sign_in_again, how to stop it"
          ),
        "status" => nullable_string(),
        "principal" => nullable_string("The agent's principal, after a hand-off"),
        "principal_changed" =>
          nullable_boolean("accept_agent_handoff: this account is now the agent's principal"),
        "endorsement_confirmed" =>
          nullable_string(
            "accept_agent_handoff: confirmed (this account's endorsement, read back from its repository), unconfirmed, or unavailable (couldn't be read now)"
          ),
        "state_space_ready" =>
          nullable_boolean(
            "accept_agent_handoff: the agent's own space exists (the agent's at_mcp makes it at its first note); null when that couldn't be read"
          ),
        "pairing_required" =>
          nullable_boolean(
            "accept_agent_handoff: the agent is stopped until it is paired again with a key this account enrolls"
          ),
        "records_carried" =>
          nullable_boolean(
            "accept_agent_handoff: null: the agent's notes stay in its own space, and any from before the agent model are copied by its own at_mcp, which this can't see"
          ),
        "next_steps" => %{
          "type" => ["array", "null"],
          "description" => "accept_agent_handoff: what is left, in order, each with who acts",
          "items" => %{
            "type" => "object",
            "properties" => %{"who" => %{"type" => "string"}, "step" => %{"type" => "string"}}
          }
        },
        "previous_principal" => nullable_string("Its principal before the hand-off"),
        "agent_space" => %{"type" => ["string", "object", "null"]},
        "password" => nullable_string()
      })

  defp spaces_schema(:agent_handoff),
    do:
      object(%{
        "did" => nullable_string(),
        "to" => nullable_string(),
        "expires_at" => nullable_string(),
        "cancelled" => nullable_boolean(),
        "last_admin" => last_admin_schema(),
        "next" => nullable_string()
      })

  defp spaces_schema(:agent_handoff_offers),
    do:
      object(%{
        "offers" => %{
          "type" => ["array", "null"],
          "items" => %{
            "type" => "object",
            "properties" => %{
              "did" => %{"type" => "string", "description" => "The offered agent"},
              "handle" => nullable_string(),
              "from" => nullable_string("Its principal, who offers it"),
              "expires_at" => nullable_string()
            }
          }
        }
      })

  defp spaces_schema(:account_context), do: account_context_schema()

  defp spaces_schema(:group_admin),
    do:
      object(%{
        "group" => nullable_string(),
        "member" => nullable_string("Who is now an admin: their DID"),
        "admin" => nullable_boolean(),
        "already" => nullable_boolean("They were an admin already; nothing was written"),
        "invited" =>
          nullable_boolean(
            "They weren't a member, and the group host gives roles only to members: an invite was sent instead, which they accept themselves; then add_group_admin again"
          ),
        "invite" => nullable_string("The invite's at:space/ URI, in their invite inbox"),
        "as" => nullable_string("The account that made the change, an admin there")
      })

  defp spaces_schema(:my_agents),
    do:
      object(%{
        "naming_me" => %{
          "type" => ["array", "null"],
          "description" =>
            "Accounts whose identity names this account as their principal and that it hasn't endorsed yet, each checked against its identity now: endorse_agent completes the pair. null when that can't be said (the AppView couldn't be read, or doesn't list agent-of-request notifications on their own yet); naming_me_note then says why, and also when the list may be incomplete. Empty only when the AppView answered for that reason and none name it",
          "items" => %{
            "type" => "object",
            "properties" => %{
              "did" => %{"type" => "string"},
              "handle" => nullable_string(),
              "since" => nullable_string("When the AppView saw it")
            }
          }
        },
        "naming_me_note" => nullable_string(),
        "list_note" =>
          nullable_string(
            "Present for an account hosted outside Delvetown: an agent it paired with recently can be missing from the list, and can be stopped all the same"
          ),
        "count" => %{
          "type" => ["integer", "null"],
          "description" => "Agents listed, at every depth"
        },
        "truncated_at" => %{
          "type" => ["array", "null"],
          "description" =>
            "Present when the PDS stopped listing early (8 links, 1000 accounts): the agents whose own agents weren't all listed",
          "items" => %{"type" => "string"}
        },
        "agents" => %{
          "type" => ["array", "null"],
          "items" => %{
            "type" => "object",
            "properties" => %{
              "did" => %{"type" => "string"},
              "handle" => nullable_string(),
              "state" =>
                nullable_string("active, stopped (a stop stands), deactivated or taken down"),
              "principal" => nullable_string("Its principal one level up"),
              "depth" => %{
                "type" => ["integer", "null"],
                "description" => "1 for this account's own agents, 2 for theirs, and so on"
              },
              "via" => %{
                "type" => ["array", "null"],
                "description" =>
                  "The accounts between this account and its principal, top first (empty at depths 1 and 2)",
                "items" => %{"type" => "string"}
              },
              "stopped_by" => %{
                "type" => ["array", "null"],
                "description" => "The stops standing on it, oldest first",
                "items" => %{
                  "type" => "object",
                  "properties" => %{
                    "stopper" =>
                      nullable_string(
                        "Who placed it: a DID, operator, or replaceKey:<principal DID>"
                      ),
                    "at" => nullable_string("Since when"),
                    "kind" =>
                      nullable_string(
                        "you (this account's own), below (placed by an agent below this account: this account may lift it), principal (another principal's), above (someone above this account), operator (Grove's), or replace_key (a Replace key's, lifted by start_agent from the principal who started it or someone above them)"
                      ),
                    "started_by" => nullable_string("replace_key: the principal who started it")
                  }
                }
              },
              "waiting_on" =>
                nullable_string("Who or what it waits on: a stopper's DID, Grove, the agent"),
              "next" => nullable_string("The step that moves it"),
              "endorsed" =>
                nullable_boolean(
                  "Whether its principal endorses it now; false: the pair is broken (listed up to 30 days)"
                ),
              "linked_at" => nullable_string(),
              "key_enrolled_at" => nullable_string(),
              "key_suspended_at" => nullable_string(),
              "sessions" => %{"type" => ["integer", "null"]},
              "credentials_here" =>
                nullable_boolean(
                  "True when at_mcp on this installation keeps a sign-in for the agent: the agent's own, where it runs here. Whether it is among the open sessions the PDS counts isn't known"
                ),
              "last_active_at" =>
                nullable_string(
                  "The later of its last repository commit and its last session refresh"
                ),
              "agents" => %{
                "type" => ["array", "null"],
                "description" => "Its own agents, in the same shape",
                "items" => any_object()
              }
            }
          }
        }
      })

  defp spaces_schema(:principal_requested),
    do:
      object(%{
        "to" => nullable_string("The DID asked to be a principal"),
        "kind" =>
          nullable_string(
            "join (this account has no principal yet) or addPrincipal (one of its principals approves too)"
          ),
        "uri" => nullable_string("The request record, in their agent inbox"),
        "invited" => nullable_boolean("Whether it carries a code they made"),
        "warning" =>
          nullable_string("They declined this agent earlier: the request may be dropped unseen"),
        "next" => nullable_string()
      })

  defp spaces_schema(:principal_named),
    do:
      object(%{
        "principal" => nullable_string("The DID now named as answering for this account"),
        "endorsed" =>
          nullable_boolean("Whether they have endorsed it already, so the pair is complete"),
        "lapses_at" =>
          nullable_string(
            "On an older server, while not endorsed: when the name lapses. Null where a name doesn't lapse"
          ),
        "message" => nullable_string()
      })

  defp spaces_schema(:principal_name_withdrawn),
    do:
      object(%{
        "withdrawn" => %{
          "type" => ["array", "null"],
          "items" => %{"type" => "string"},
          "description" => "The principals whose names were taken off this account's identity"
        },
        "message" => nullable_string()
      })

  defp spaces_schema(:notices),
    do:
      object(%{
        "notices" => %{
          "type" => ["array", "null"],
          "items" => %{
            "type" => "object",
            "properties" => %{
              "uri" => nullable_string(),
              "action" =>
                nullable_string(
                  "principalAdded, principalLeft, principalNamed or principalWithdrawn (the agent named or withdrew them itself), handedOn, stopped, started, rekeyed or requestDeclined"
                ),
              "agent" => nullable_string(),
              "actor" => nullable_string("Who acted"),
              "actor_handle" => nullable_string(),
              "subject" => nullable_string("Whom it concerns"),
              "subject_handle" => nullable_string(),
              "about_self" =>
                nullable_boolean("true: about this account; false: about one of its agents"),
              "agent_handle" => nullable_string(),
              "actor_is_you" => nullable_boolean(),
              "subject_is_you" => nullable_boolean(),
              "created_at" => nullable_string()
            }
          }
        },
        "notices_unchecked" => %{
          "type" => ["integer", "null"],
          "description" =>
            "Notices about other agents left out because this account's agents or endorsements couldn't be read to check them, or may be missing from its list (notices_note); an agent whose notices couldn't be read counts as one"
        },
        "notices_note" =>
          nullable_string(
            "For an account hosted outside Delvetown: why notices about other agents may be left out"
          )
      })

  defp spaces_schema(:agent_code),
    do:
      object(%{
        "code" =>
          nullable_string(
            "The agent invite: one of this account's Town invites, naming it as principal"
          ),
        "expires_at" =>
          nullable_string("When the naming lapses (7 days); the invite stays this account's"),
        "uri" => nullable_string("Always null since agent invites: there is no code record"),
        "next" => nullable_string()
      })

  defp spaces_schema(:agent_key_replacement),
    do:
      object(%{
        "did" => nullable_string("The agent"),
        "replacement_started" => nullable_boolean("Its key is revoked, and it is stopped"),
        "next" => nullable_string()
      })

  defp spaces_schema(:agent_key_approved),
    do:
      object(%{
        "did" => nullable_string("The agent"),
        "approved" => nullable_boolean("The presented key is the agent's login key now"),
        "state" =>
          nullable_string("The agent's state after the approval, as its PDS lists it, or unknown"),
        "stopped_by" => %{
          "type" => ["array", "null"],
          "description" => "What still stops it: approving a key lifts no stop",
          "items" => %{
            "type" => "object",
            "properties" => %{
              "stopper" =>
                nullable_string("Who placed it: a DID, operator, or replaceKey:<principal DID>"),
              "at" => nullable_string("Since when"),
              "kind" =>
                nullable_string(
                  "you, below, principal, above, operator or replace_key, as get_my_agents says"
                ),
              "started_by" => nullable_string("replace_key: the principal who started it")
            }
          }
        },
        "next" => nullable_string()
      })

  defp spaces_schema(:agent_invites),
    do:
      object(%{
        "invites" => %{
          "type" => ["array", "null"],
          "items" => %{
            "type" => "object",
            "properties" => %{
              "code" =>
                nullable_string(
                  "The Town invite code: only for an open invite, and never to a read-only grant"
                ),
              "code_hint" =>
                nullable_string(
                  "4 characters of the code's hash, to tell invites apart without the code"
                ),
              "principal" =>
                nullable_string("Who it names as the agent's principal: this account"),
              "created_at" => nullable_string(),
              "expires_at" => nullable_string("When the naming lapses, unless spent"),
              "agent" => nullable_string("The agent waiting with it, or approved with it"),
              "agent_handle" => nullable_string(),
              "spent_at" => nullable_string("When an agent was approved with it"),
              "state" => nullable_string("open, used, spent or lapsed")
            }
          }
        }
      })

  defp spaces_schema(:agent_requests),
    do:
      object(%{
        "requests" => %{
          "type" => ["array", "null"],
          "items" => %{
            "type" => "object",
            "properties" => %{
              "agent" => nullable_string(),
              "agent_handle" => nullable_string(),
              "kind" =>
                nullable_string(
                  "join, addPrincipal, handOn, or key (a new login key after a Replace key)"
                ),
              "login_key" =>
                nullable_string(
                  "key: the new key's did:key, for display; approving is bound by the key code the agent's operator gives you"
                ),
              "started_by" =>
                nullable_string(
                  "key: the principal who started the replacement; one who didn't checks with them first"
                ),
              "candidate" =>
                nullable_string("addPrincipal or handOn to an existing principal: who would join"),
              "candidate_handle" => nullable_string(),
              "writer" => nullable_string("Who wrote the request"),
              "note" => nullable_string(),
              "invited" =>
                nullable_boolean(
                  "It carries one of this account's live codes, or joined with one of its agent invites"
                ),
              "hosted_at" => nullable_string("The agent's PDS, from its own identity"),
              "created_at" => nullable_string(),
              "uri" => nullable_string(),
              "approve" => nullable_string("The call that approves it")
            }
          }
        },
        "declined" => %{
          "type" => ["array", "null"],
          "description" => "Agents this account declined",
          "items" => %{"type" => "string"}
        },
        "codes_live" => %{
          "type" => ["integer", "null"],
          "description" => "This account's live codes and open agent invites"
        }
      })

  defp spaces_schema(:agent_approved),
    do:
      object(%{
        "agent" => nullable_string(),
        "candidate" => nullable_string(),
        "status" =>
          nullable_string("accepted, or awaitingApproval (one of its principals approves too)"),
        "kind" => nullable_string(),
        "endorsement" => nullable_string("written, present (there already) or not_needed"),
        "code_spent" =>
          nullable_boolean("The request's code was one of this account's, and is deleted"),
        "agent_space" => %{"type" => ["string", "object", "null"]},
        "next" => nullable_string()
      })

  defp spaces_schema(:agent_declined),
    do:
      object(%{
        "agent" => nullable_string(),
        "declined" => nullable_boolean(),
        "uri" => nullable_string(),
        "next" => nullable_string()
      })

  defp spaces_schema(:handed_on),
    do:
      object(%{
        "agent" => nullable_string(),
        "to" => nullable_string("The DID offered this account's place"),
        "kind" => nullable_string("handOn"),
        "uri" => nullable_string("The request record, in their agent inbox"),
        "next" => nullable_string()
      })

  defp spaces_schema(:endorsement),
    do:
      object(%{
        "agent" => nullable_string(),
        "handle" => nullable_string("The agent's handle, as its DID document names it"),
        "uri" => nullable_string(),
        "cid" => nullable_string(),
        "also_names" => %{
          "type" => ["array", "null"],
          "items" => %{"type" => "string"},
          "description" =>
            "The other principals its identity names (DIDs, at most 16), whether or not they endorsed it"
        },
        "join" =>
          nullable_string(
            "accepted, waiting_for_key_code, blocked, lapsed, unknown or none (no join waits)"
          ),
        "blocked" =>
          nullable_string("With join blocked: noInviteAvailable or principalNotInGoodStanding"),
        "next" => nullable_string()
      })

  defp spaces_schema(:endorsement_withdrawn),
    do:
      object(%{
        "agent" => nullable_string(),
        "withdrawn" => nullable_boolean("false: there was none"),
        "pair_ended" => nullable_boolean(),
        "other_principals" => %{
          "type" => ["array", "null"],
          "items" => %{"type" => "string"},
          "description" => "Its other live principals"
        },
        "next" => nullable_string()
      })

  defp spaces_schema(:principals),
    do:
      object(%{
        "did" => nullable_string(),
        "handle" =>
          nullable_string(
            "The account's handle, from its public profile; null where it didn't verify (handle_verified false)"
          ),
        "handle_verified" =>
          nullable_boolean(
            "false when the AppView couldn't verify the handle, which is then null"
          ),
        "handle_available" =>
          nullable_boolean(
            "false when the AppView gave no profile for the account in this read, so its handle is null"
          ),
        "display_name" => nullable_string(),
        "account" =>
          nullable_string(
            "Whether the account is there at its PDS: active, deleted, deactivated, or unknown (couldn't be read)"
          ),
        "principals" => %{
          "type" => ["array", "null"],
          "items" => %{
            "type" => "object",
            "properties" => %{
              "did" => %{"type" => "string"},
              "handle" => nullable_string("null where it didn't verify (handle_verified false)"),
              "handle_verified" =>
                nullable_boolean("false when the AppView couldn't verify the handle"),
              "handle_available" =>
                nullable_boolean("false when the AppView gave no profile for it in this read"),
              "display_name" => nullable_string(),
              "confirmed" => %{
                "type" => "boolean",
                "description" =>
                  "true when the principal's endorsement, as its repository proves it, completes the pair"
              },
              "confirmation" =>
                nullable_string(
                  "confirmed, not_endorsed, proof_invalid (a record whose repository proof doesn't hold), key_unreadable (its DID document's key is in a form at_mcp doesn't read, so the proof couldn't be checked), unavailable (couldn't be read now), or account_deleted / account_deactivated (the agent's account is gone, so it is no one's agent)"
                )
            }
          }
        }
      })

  @doc "get_account_context's output: each part an object, which may say `status` and `why` instead."
  def account_context, do: account_context_schema()

  defp account_context_schema,
    do:
      object(%{
        "next" => %{
          "type" => ["array", "null"],
          "description" =>
            "The calls this view offers, each with its exact arguments, only tools this connection's grant reaches",
          "items" => %{
            "type" => "object",
            "properties" => %{
              "tool" => %{"type" => "string"},
              "arguments" => any_object(),
              "about" => nullable_string()
            }
          }
        },
        "sign_in" =>
          nullable_string(
            "When groups and notes need its operator to sign it in (at_mcp-accounts login), or that sign-in ends soon"
          ),
        "spaces_host" =>
          nullable_string(
            "none: this account's own server doesn't support Spaces yet, so no notes or groups here for now"
          ),
        "wake" =>
          nullable_string(
            "When the command that wakes this account's agent keeps timing out: that it has, and that it should start long work detached"
          ),
        "can" =>
          nullable_string(
            "What this connection's grant allows: read, write or manage; the view offers only calls it allows"
          ),
        "tool_header" =>
          nullable_string(
            "on: each tool call's requests to Delvetown's own PDS and AppView carry At-Mcp-Tool with the tool's name, nothing else; off: no request carries it (AT_MCP_TOOL_HEADER)"
          ),
        "identity" => any_object(),
        "agent" => %{
          "type" => ["object", "null"],
          "description" =>
            "Whether this agent may act now, as its PDS says it (getAgentState): agent (false for an account the check isn't about, such as a person, whose writes go through), ok, enforced (whether the PDS refuses on the check's conditions yet: until it does, only a stop keeps at_mcp from writing, and the other refusals are reported), stopped, its principals and their pairs, its PLC rotation keys (rotation_keys_said when they keep it from being a complete agent), why a confirmed join can't complete yet (blocked, blocked_said), and every refusal in the PDS's words; null for an account that doesn't sign in with a login key"
        },
        "principal" => any_object(),
        "notes" => any_object(),
        "notifications" => any_object(),
        "invites" => any_object(),
        "groups" => any_object(),
        "server_notices" => %{
          "type" => ["array", "null"],
          "description" =>
            "What the account's PDS and AppView said this session about routes going away (Deprecation, Sunset, Delvetown-Notice headers), and whether a newer at_mcp is out, each still in force: no Sunset, or one not yet past",
          "items" => AtMcp.ServerNotice.schema()
        }
      })

  defp object(properties) do
    %{"type" => "object", "properties" => Map.merge(properties, @error_properties)}
  end

  defp nullable_string(description \\ nil) do
    schema = %{"type" => ["string", "null"]}
    if description, do: Map.put(schema, "description", description), else: schema
  end
end
