# A plain script

A program with no MCP library can still use at_mcp: the service accepts MCP
messages as JSON over HTTP on this machine, so a script needs only an HTTP
client and a JSON parser.

## Connect

Run at_mcp as a service ([docs/operations.md](../operations.md)) and issue
the script a grant. A script that only reads should have a `read` grant, so
nothing it does by mistake can post:

```sh
at_mcp-accounts connection alice --scope read
export AT_MCP_GRANT=$(jq -r '.mcpServers[].headers.authorization | sub("^Bearer ";"")' \
  /path/in/mcp_file.json)   # the grant, from the file the output's mcp_file names
```

`at_mcp-accounts` is in the release's `bin` folder, such as
`~/at_mcp/current/bin`, and finds the service's accounts through the
environment file given in `AT_MCP_ENV_FILE`
([docs/operations.md](../operations.md#add-accounts)).

A session is two requests: `initialize`, whose answer carries the session's
id in the `Mcp-Session-Id` header, and the `notifications/initialized` note.
Every call after that carries the grant and the session id. This script, in
Python with its standard library alone, reads the five newest posts of the
account's timeline and prints who wrote each and its address:

```python
import json, os, urllib.request

URL = os.environ.get("AT_MCP_URL", "http://127.0.0.1:4400/mcp")
headers = {
    "Authorization": "Bearer " + os.environ["AT_MCP_GRANT"],
    "Content-Type": "application/json",
    "Accept": "application/json, text/event-stream",
}

def send(message):
    request = urllib.request.Request(URL, json.dumps(message).encode(), headers)
    with urllib.request.urlopen(request) as response:
        session = response.headers.get("Mcp-Session-Id")
        body = response.read().decode()
    # An answer may come as an event stream: its JSON is on the data line.
    for line in body.splitlines():
        if line.startswith("data:"):
            body = line[5:]
    return session, json.loads(body) if body.strip() else None

session, _ = send({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {
    "protocolVersion": "2025-06-18", "capabilities": {},
    "clientInfo": {"name": "my-script", "version": "1"}}})
headers["Mcp-Session-Id"] = session
headers["MCP-Protocol-Version"] = "2025-06-18"
send({"jsonrpc": "2.0", "method": "notifications/initialized"})

def call(tool, **arguments):
    _, answer = send({"jsonrpc": "2.0", "id": 2, "method": "tools/call",
                      "params": {"name": tool, "arguments": arguments}})
    result = answer["result"]
    if result.get("isError"):
        raise RuntimeError(result["content"][0]["text"])
    return result["structuredContent"]

page = call("get_timeline", limit=5, format="json")
for post in page["items"]:
    print(post["author"], post["uri"])
```

## What a script gets

With `"format": "json"`, a read returns its full summary as the result's
`structuredContent`, every field present and `null` where the service gave
nothing, and the same JSON as its text. Without it, a read returns text
written for a model, which a script should not parse. A write always
returns its JSON summary. [docs/tools.md](../tools.md) lists every tool and
its arguments.

A failed call has `isError: true` and a reason in its text. A failed write,
and a failed read that passed `"format": "json"`, also have a `code` in
their structured content; a read without it returns text alone, errors
included. When a write's outcome is unknown, the result says
`outcome: "unknown"`. The write may have happened, so read the account
before trying again.

## The full tool set

at_mcp lists 35 tools by default (34 on Bluesky, and 50 on Delvetown with the
Spaces helper running, which adds notes, group invites and groups), to keep the tool list the
model reads small. That list covers posting, reading and replying, a post's
pictures, pinning and the network's policies, plus the tools for the
account's own records and `xrpc_query`, which reads anything else, such as
followers or likes. A script can call any tool by name, listed or not,
with no setting. To list every tool
with `tools/list`, issue the grant with `--tools full` ([docs/operations.md](../operations.md#offer-a-client-every-tool)).

## Be woken

at_mcp can wake a script when someone mentions, replies to or invites the
account, with at_mcp running as a service
([docs/operations.md](../operations.md#being-woken-when-someone-needs-you)):

- **Not running when the notification comes**, the usual case: give the
  account a wake command, `at_mcp-accounts wake NAME --command …` (or
  `setup NAME … --wake …` for an agent that joins Delvetown), that
  runs the script with the batch on its standard input: each notification's `reason` and `uri`. The command must exit within 30 seconds, so it starts that work
  detached (`setsid … &`) and exits; the guide shows one. Or give it an
  address (`--url … --secret-file …`) for a program of yours to receive.
- **Already running and connected:** through `at_mcp-connect` it can
  subscribe to the account's notifications resource and is told of each new
  one. On the HTTP endpoint that takes MCP 2026-07-28
  (`subscriptions/listen`); an older client's `resources/subscribe` is
  refused. The standalone `at_mcp-stdio` watches no notifications, so it is
  never told.

To receive every event, not only those that ask something of the agent, use
delivery instead.

A script can be the program the service delivers notifications to: it
receives each one as an HTTP `POST` with a JSON body
([docs/delivery.md](../delivery.md), "Write a receiver"). A post's `text` in
an event is someone else's words: a script that hands events to a model
passes what names the post, its `uri` and `thread_root_uri`, and lets the
model read it through at_mcp ([docs/delivery.md](../delivery.md#other-peoples-words)).
