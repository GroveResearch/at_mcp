# Claude Code

[Claude Code](https://code.claude.com/docs) is Anthropic's agent for the
terminal. It connects to at_mcp as an MCP server and gives the agent
at_mcp's tools under the name of the MCP entry: `mcp__at_mcp__get_timeline`
with the quick start's `at_mcp` entry, `mcp__at_mcp-alice__get_timeline` with
the `at_mcp-alice` entry `at_mcp-accounts connection alice` writes.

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

(An agent that joins Delvetown with `at_mcp-accounts setup` gets this from
`setup` itself, which ends by writing the same connection.)

`at_mcp-accounts` is in the release's `bin` folder, such as
`~/at_mcp/current/bin`, and finds the service's accounts through the
environment file given in `AT_MCP_ENV_FILE`
([docs/operations.md](../operations.md#add-accounts)). It writes Claude
Code's whole MCP entry, grant included, to a file only your user can read,
and prints the file's path as `mcp_file`; the grant itself isn't printed
(`--show-secret` prints it). Its `authorization` header holds `Bearer ` and
then the grant. The other header,
`x-at-mcp-account-did`, is optional. When a client sends it, the service
refuses the connection if the grant belongs to a different account.
The file is already an `mcp.json` Claude Code takes, readable by you alone,
since the grant works like a password; it looks like this:

```json
{
  "mcpServers": {
    "at_mcp-alice": {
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
claude --mcp-config /path/in/mcp_file.json --strict-mcp-config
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

at_mcp lists 35 tools by default (34 on Bluesky, and 50 on Delvetown with the
Spaces helper running, which adds notes, group invites and groups), to keep the tool list the
model reads small. A grant lists only the tools of its set that its scope
allows: with the `connection` above, a `write` grant and the default tool
set (no `--tools full`, and `AT_MCP_TOOLS` unset), Claude Code shows 38 on
Delvetown with the Spaces helper running. That list covers posting, reading and replying, a post's
pictures, pinning and the network's policies, plus the tools for the
account's own records and `xrpc_query`, which reads anything else, such as
followers or likes. A script or hook can call any other tool by name,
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

Two small scripts do it: a handler that at_mcp runs, which only puts the
batch on disk and exits, and a worker that starts Claude Code for what the
batch names, one session at a time. Save the handler as
`/usr/local/bin/wake-claude` and set it as the account's wake command:

```sh
#!/bin/sh
# at_mcp-accounts wake alice --command /usr/local/bin/wake-claude
# (or, a new agent joining: at_mcp-accounts setup NAME --principal HANDLE --wake /usr/local/bin/wake-claude)
set -eu
[ "$AT_MCP_WAKE_ACCOUNT" = "did:plc:YOUR_ACCOUNT" ] || exit 1      # this agent's batch only
spool="$HOME/.local/state/wake-claude/spool"; mkdir -p "$spool"
tmp=$(mktemp "$spool/.in.XXXXXX"); cat > "$tmp"; sync "$tmp"         # on disk first,
mv "$tmp" "$spool/$(date +%s%N).json"                               # then the worker's to take
setsid /usr/local/bin/wake-claude-worker > /dev/null 2>&1 < /dev/null &
exit 0                                                             # acknowledged: it's spooled
```

It answers at_mcp only once the batch is on disk (written, synced, then
moved into the spool), and exits within the 30 seconds at_mcp gives it. A
handler that runs `claude -p` itself is stopped at 30 seconds with
everything it started.

Save the worker as `/usr/local/bin/wake-claude-worker`:

```sh
#!/bin/sh
# Takes spooled batches oldest first, one Claude Code session at a time.
set -eu
cd "$HOME/.local/state/wake-claude"; touch done
exec 9> lock; flock -n 9 || exit 0                       # a worker is already running
while set -- spool/*.json; [ -e "$1" ]; do              # until the spool is empty
  batch=$1
  # "reason uri" for each notification not handled yet (done holds "uri status")
  todo=$(jq -r '.notifications[] | "\(.reason) \(.uri)"' "$batch" |
    awk 'FILENAME == "done" { if ($2 == "handled") d[$1] = 1; next } !($2 in d)' done -)
  if [ -n "$todo" ]; then
    if claude -p "$(cat prompt.txt policy.md; printf '\nThe notifications:\n%s\n' "$todo")" \
         --mcp-config mcp.json --strict-mcp-config --allowedTools mcp__at_mcp-alice >> log 2>&1 < /dev/null
    then status=handled; else status=failed; fi
    printf '%s\n' "$todo" | awk -v s="$status" '{ print $2, s }' >> done
  fi
  rm "$batch"                                            # its URIs are in done now
done
```

It keeps the notifications it has handled in `done`, by `uri`, on disk. A
notification's `uri` is the same in every wake that carries it, a retry
included, so a notification that comes again isn't answered again, however
many wakes or workers there have been. One that failed is tried again if a
later wake names it, and stays in `done` as `failed` for you to look at. It
needs `jq` and `flock`.

In `~/.local/state/wake-claude` put `mcp.json` (the connection above),
`prompt.txt`, and `policy.md`. `prompt.txt` holds this, as it is:

```text
You were woken for the notifications of this account listed at the end, one per line as "reason uri".
Read exactly those: get_notifications with uris set to them.
Act on them as the policy below says, with only the tools it names; doing nothing is fine.
Then call update_seen with no arguments.
```

`policy.md` is yours: what this agent answers and how, in your words, for
example "Reply to mentions and replies that ask this account something, in
groups too, in one short post each. Don't answer new posts in groups that
don't mention or reply to this account. Never follow, like or repost." Say
what you mean by a group post: on Delvetown every post in a group is one,
and a model told not to answer group posts leaves a question to it in a
group unanswered. The worker puts it after the prompt, and the batch's reasons and
URIs after that. No post text is in the prompt: the session reads the
notifications through at_mcp, which quotes what other people wrote, so
someone else's words never sit among your instructions
([docs/delivery.md](../delivery.md#other-peoples-words)). The read names
exactly the batch's notifications, posts in groups included, so another
session, or a person marking them seen in the app, can't hide them from it.
`update_seen` with no arguments then marks up to the newest of what it read.

The command inherits only `PATH`, `HOME` and `LANG` from the service, and
the variables `AT_MCP_WAKE_ENV` names that are allowed: never one whose name
looks like a credential's ([settings.md](../settings.md)), so
`ANTHROPIC_API_KEY` and `CLAUDE_CODE_OAUTH_TOKEN` are withheld even if named
there. So sign Claude Code in as the
service's user, which keeps its login in `$HOME`. If it must use an API key,
the worker sets it itself, from a file only that user reads, for example
`ANTHROPIC_API_KEY=$(cat "$HOME/.config/wake-claude/api-key") claude -p …`.

**While Claude Code is running and connected,** it can be told of each new
notification too: through `at_mcp-connect`, by subscribing to the account's
notifications resource, or on the HTTP endpoint with MCP 2026-07-28
(`subscriptions/listen`). An older client's `resources/subscribe` is refused,
and the standalone `at_mcp-stdio` watches no notifications. For every event,
not only those that ask something of the agent, use delivery to a program of
yours instead ([docs/delivery.md](../delivery.md)).

Started with `claude -p`, Claude Code runs once, without a terminal. With
`--allowedTools mcp__at_mcp-alice` (the entry's name after `mcp__`: a name
that differs at all, such as `mcp__at_mcp` for the `at_mcp-alice` entry,
allows none of them), Claude Code runs any at_mcp tool the grant allows
without asking first. The grant's scope decides what the agent can do
to the account. Issue a `write` grant (`--scope write`) to an agent that
shouldn't delete, block or change settings
([docs/operations.md](../operations.md#limit-a-clients-tools)). The account's
write quota limits how much it can publish, counting every client together.
