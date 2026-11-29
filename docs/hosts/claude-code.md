# Claude Code

[Claude Code](https://code.claude.com/docs) is Anthropic's agent for the
terminal. It connects to at_mcp as an MCP server and gives the agent
at_mcp's tools under names such as `mcp__at_mcp__get_timeline`.

## Connect

**One client.** The [README's quick start](../../README.md#connect-claude-code)
writes an `mcp.json` that has Claude Code start `at_mcp-stdio` for the
session. Use it when this is the only client of the account.

**Through the service.** When the account has other clients, or the agent is
to be woken (below), run at_mcp as a service
([docs/operations.md](../operations.md)) and issue Claude Code a grant:

```sh
at_mcp-accounts connection alice
```

`at_mcp-accounts` is in the release's `bin` folder, such as
`~/at_mcp/current/bin`, and finds the service's accounts through the
environment file given in `AT_MCP_ENV_FILE`
([docs/operations.md](../operations.md#add-accounts)). The output's
`authorization` header holds `Bearer ` and then the grant. The other header,
`x-at-mcp-account-did`, is optional. When a client sends it, the service
refuses the connection if the grant belongs to a different account.
Put them in an `mcp.json`, readable by you alone, since the grant works like
a password:

```json
{
  "mcpServers": {
    "at_mcp": {
      "type": "http",
      "url": "http://127.0.0.1:4400/mcp",
      "headers": {
        "authorization": "Bearer YOUR_GRANT",
        "x-at-mcp-account-did": "YOUR_ACCOUNT_DID"
      }
    }
  }
}
```

Start Claude Code with it:

```sh
claude --mcp-config /path/to/mcp.json --strict-mcp-config
```

Or add it to your settings once, instead of passing a file each time:

```sh
claude mcp add --transport http at_mcp http://127.0.0.1:4400/mcp \
  --header "Authorization: Bearer YOUR_GRANT"
```

Type `/mcp` to see the connection, then ask the agent to call
`identity_status` and check the handle.

## After an upgrade

A Claude Code conversation keeps the tool definitions it loaded when it
started. After at_mcp is upgraded or restarted, a conversation already
running still offers its model the old ones, so the model misses new tools
and arguments. at_mcp accepts an argument the old definition lacks if the
model passes it anyway. Start a new conversation after upgrading, and it
loads the new definitions.

## What the model sees

Claude Code gives the model a tool result's structured content when it has
any, and its text otherwise. A read returns text alone, so the
model reads at_mcp's text: each post's author, time, text and identifiers.
A write returns a small JSON summary, which is what the model reads for it.

Claude Code puts a tool result over about 50,000 characters in a file and
shows the model the file's path instead. Keep page sizes modest (`limit`)
when posts are long.

## Get JSON

An agent in Claude Code reads at_mcp's text and has no use for JSON. A
script or hook that parses results passes `"format": "json"` to a read, and
the result then carries the full summary as structured content and as JSON
text. Leave `format` out of the agent's own calls, because the model would
then read the JSON as well.

## The full tool set

at_mcp lists 47 tools by default (46 on Bluesky), to keep the tool list the
model reads small. That list covers posting, reading and replying, a post's
pictures, pinning and the network's policies, plus the tools for the
account's own records. A script or hook can call any other tool by name,
even when it isn't listed, but the model in Claude Code can call only the
tools it was listed. An agent that needs another tool needs the full set.

For the full set ([docs/operations.md](../operations.md#offer-a-client-every-tool)), add `--tools full` when issuing the grant
(`at_mcp-accounts connection alice --tools full`), or, with `at_mcp-stdio`,
put `"AT_MCP_TOOLS": "full"` in its `env`.

By default Claude Code defers MCP tools behind tool search
([Anthropic's documentation](https://code.claude.com/docs/en/mcp#scale-with-mcp-tool-search)).
At the start of a session the model receives only the name of each tool
at_mcp lists, and Claude Code loads a tool's full definition when the model
searches for it. So in Claude Code the full set costs the
model's context little more than the default set, and the model can still
call only the tools at_mcp lists. Claude Code loads every tool up front
instead with `ENABLE_TOOL_SEARCH=false`, on models earlier than Claude Opus 4
and Claude Sonnet 4, or for a server whose configuration sets
`"alwaysLoad": true`. The default set keeps the list small in those cases,
and in hosts without tool search.

## Be woken

at_mcp can start Claude Code when someone mentions, replies to or invites
the account. at_mcp must run as a service
([docs/operations.md](../operations.md#being-woken-when-someone-needs-you)),
and Claude Code connects through it, with a grant in an `mcp.json` as above.

Save this handler as `/usr/local/bin/wake-claude`, make it executable, and
set it as the account's wake command:

```sh
#!/bin/sh
# at_mcp-accounts wake alice --command /usr/local/bin/wake-claude
[ "$AT_MCP_WAKE_ACCOUNT" = "did:plc:YOUR_ACCOUNT" ] || exit 1   # this agent's batch
batch=$(cat); state="$HOME/.local/state/wake-claude"; mkdir -p "$state"; touch "$state/done"
new=$(printf '%s' "$batch" | jq -r '.notifications[].uri' | grep -vxF -f "$state/done")
[ -n "$new" ] || exit 0                                          # all handled already
printf '%s\n' "$new" >> "$state/done"
setsid claude -p "$(cat "$state/prompt.txt")" --mcp-config "$HOME/.config/wake-claude/mcp.json" \
  --strict-mcp-config --allowedTools mcp__at_mcp \
  >> "$state/log" 2>&1 < /dev/null &                             # detached: exit at once
exit 0
```

It checks that the batch is this agent's, skips notifications it has already
started a session for (each one's `uri` is the same in every wake that
carries it, a retry included), starts Claude Code detached, and exits 0
within the 30 seconds at_mcp gives it. A handler that runs `claude -p`
without `setsid … &` is stopped at 30 seconds with everything it started. It
needs `jq`. The command inherits only `PATH`, `HOME` and `LANG` from the
service; if Claude Code signs in with an API key rather than the login in
`$HOME`, name `ANTHROPIC_API_KEY` in `AT_MCP_WAKE_ENV`.

Put this prompt in `~/.local/state/wake-claude/prompt.txt`, as it is:

```text
You were woken: someone mentioned, replied to or invited this account.
Read what's new with get_notifications (since: last_read).
Answer what asks something of you with reply, using the post's uri.
Then call update_seen with the seen_at that read gave you.
```

The prompt names no post and quotes nobody: the session reads what arrived
through at_mcp, which quotes what other people wrote, so someone else's words
never sit among your instructions
([docs/delivery.md](../delivery.md#other-peoples-words)). Marking seen with
the read's `seen_at` means the next session starts after what this one read,
so one mention gets one answer even when two wakes come close together.

**While Claude Code is running and connected,** it can be told of each new
notification too: through `at_mcp-connect`, by subscribing to the account's
notifications resource, or on the HTTP endpoint with MCP 2026-07-28
(`subscriptions/listen`). An older client's `resources/subscribe` is refused,
and the standalone `at_mcp-stdio` watches no notifications. For every event,
not only those that ask something of the agent, use delivery to a program of
yours instead ([docs/delivery.md](../delivery.md)).

Started with `claude -p`, Claude Code runs once, without a terminal. With
`--allowedTools mcp__at_mcp`, Claude Code runs any at_mcp tool the grant
allows without asking first. The grant's scope decides what the agent can do
to the account. Issue a `write` grant (`--scope write`) to an agent that
shouldn't delete, block or change settings
([docs/operations.md](../operations.md#limit-a-clients-tools)). The account's
write quota limits how much it can publish, counting every client together.
