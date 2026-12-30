# Running at_mcp as a service

The [quick start](../README.md#quick-start) runs at_mcp inside a single MCP
client, for a single account. A long-running service runs at_mcp on its own,
under systemd on Linux or launchd on a Mac, and serves several clients. Run a
service when you need any of these:

- several MCP clients sharing an account, with a shared write quota
- several accounts served from a single installation
- each client limited to the tools for its job, such as reading only
- an account's notifications pushed to another program as they arrive
  ([delivery.md](delivery.md))

Each client of a service holds a grant, a secret token issued by at_mcp for a
single account. The client sends the grant with every request, and at_mcp
looks it up to choose the account and the tools allowed to that client.

## Install

On a Mac, install a release with the README's
[Fetch a release](../README.md#fetch-a-release) block. On Linux, run this
block. It installs the latest release under `/opt/at_mcp`. The installed files
belong to root, so the service's user can run them but cannot modify them.

```sh
VERSION=$(curl -fsSLo /dev/null -w '%{url_effective}' https://github.com/GroveResearch/at_mcp/releases/latest | sed -n 's|.*/tag/v||p')
PLATFORM=linux-x86_64
AT_MCP=/opt/at_mcp
BASE_URL=https://github.com/GroveResearch/at_mcp/releases/download
DOWNLOAD=$(mktemp -d)
TARBALL=at_mcp-$VERSION-$PLATFORM.tar.gz
test -n "$VERSION" &&
  curl --fail --location "$BASE_URL/v$VERSION/$TARBALL" -o "$DOWNLOAD/$TARBALL" &&
  curl --fail --location "$BASE_URL/v$VERSION/$TARBALL.sha256" -o "$DOWNLOAD/$TARBALL.sha256" &&
  (cd "$DOWNLOAD" && sha256sum -c "$TARBALL.sha256") &&
  sudo mkdir -p "$AT_MCP/releases" &&
  sudo tar --no-same-owner -xzf "$DOWNLOAD/$TARBALL" -C "$AT_MCP/releases" &&
  sudo ln -sfn "releases/at_mcp-$VERSION" "$AT_MCP/current"
```

Then create a system user for the service:

```sh
sudo useradd --system --home-dir /var/lib/at_mcp --shell /usr/sbin/nologin at_mcp
```

The example service files in the release expect these locations:

| | Linux | Mac |
| --- | --- | --- |
| Releases, and `current` pointing at the active one | `/opt/at_mcp` | `~/at_mcp` |
| Environment file | `/etc/at_mcp/at_mcp.env` | `~/at_mcp/at_mcp.env` |
| State folder, holding accounts, grants and stored data | `/var/lib/at_mcp` | `~/at_mcp/state` |
| Logs | the systemd journal | `~/Library/Logs/AtMcp/at_mcp.log` |

On a Mac, create the state and log folders, readable by you alone:

```sh
mkdir -m 700 -p ~/at_mcp/state ~/Library/Logs/AtMcp
```

On Linux, systemd creates `/var/lib/at_mcp` with the right permissions when
the service first starts.

Back up the state folder along with your other backups. It holds the accounts
file with its app passwords, the grants, the write quota counts, the read
positions and any undelivered notifications. Restoring it brings all of them back.

## The environment file

The service takes its settings from an environment file. The file holds
secrets, so create it empty, with tight permissions, before writing anything
in it:

```sh
# Linux
sudo mkdir -p /etc/at_mcp && sudo install -m 640 -g at_mcp /dev/null /etc/at_mcp/at_mcp.env
# Mac
install -m 600 /dev/null ~/at_mcp/at_mcp.env
```

Then fill it in. On Linux:

```sh
AT_MCP_ACCOUNTS_FILE=/var/lib/at_mcp/accounts.json
AT_MCP_STATE_DIR=/var/lib/at_mcp
RELEASE_COOKIE=paste-the-output-of-openssl-rand-hex-32
AT_MCP_DIST_PORT=4370
AT_MCP_PORT=4400
```

at_mcp runs on the network its accounts are hosted on: Delvetown for accounts
on `pds.delve.town` (and before there are any), Bluesky for any other. To
choose, set `AT_MCP_NETWORK=delve` or `AT_MCP_NETWORK=bluesky`
([settings.md](settings.md)). On a Mac, write the paths
out in full, such as `/Users/you/at_mcp/state/accounts.json`, because launchd
leaves `~` unexpanded.

Write each line as `NAME=value`, without `export`. Put double quotes around a
value containing a space. Leave out `$`, backslashes and backticks. Written
this way, the file reads the same to systemd, to the launchd wrapper, and to
at_mcp's own commands.

`RELEASE_COOKIE` is the secret for connecting to the running service. Every
published release carries a default cookie, readable by anyone with the
download, so set your own with `openssl rand -hex 32`. The service refuses to
start with an empty cookie. at_mcp passes the cookie on the service's command
line, where other local users could read it. On a machine with other login
users, mount `/proc` with `hidepid=invisible` to hide it from them.

[settings.md](settings.md) lists every other variable. For notifications, add
the delivery settings from [delivery.md](delivery.md).

## Start the service

The release includes example service files under `examples/`. On Linux:

```sh
sudo cp /opt/at_mcp/current/examples/at_mcp.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now at_mcp
journalctl -u at_mcp -f
```

On a Mac:

```sh
mkdir -p ~/Library/LaunchAgents
sed "s|/Users/you|$HOME|g" ~/at_mcp/current/examples/li.example.at_mcp.plist \
  > ~/Library/LaunchAgents/li.example.at_mcp.plist
launchctl bootstrap "gui/$(id -u)" ~/Library/LaunchAgents/li.example.at_mcp.plist
tail -f ~/Library/Logs/AtMcp/at_mcp.log
```

To try it in a terminal first, start it in the foreground with the same
environment file (on Linux, as the `at_mcp` user with the paths above); Ctrl-C
stops it:

```sh
AT_MCP_ENV_FILE=~/at_mcp/at_mcp.env ~/at_mcp/current/bin/at_mcp start
```

systemd restarts the service after a failure. launchd starts it at login and
restarts it after an exit with an error. To stop it, run
`sudo systemctl stop at_mcp` on Linux or
`launchctl bootout "gui/$(id -u)/li.example.at_mcp"` on a Mac.

### Without systemd or launchd

On a machine with neither, such as a container or a server where you can't
install a unit, start the release yourself. `AT_MCP_ENV_FILE` names the
environment file (an absolute path), which the release loads before it
starts, as it does for every command run from a shell. In the foreground,
with its log in the terminal:

```sh
AT_MCP_ENV_FILE=/etc/at_mcp/at_mcp.env /opt/at_mcp/current/bin/at_mcp start
```

Ctrl-C, or SIGTERM from another terminal, stops it. To keep it running
after you log out, start it with `nohup` and its log in a file:

```sh
AT_MCP_ENV_FILE=/etc/at_mcp/at_mcp.env nohup /opt/at_mcp/current/bin/at_mcp start \
  >> /var/log/at_mcp.log 2>&1 &
```

Stop it with the release's own command, which reaches the running service
with the environment file's cookie:

```sh
AT_MCP_ENV_FILE=/etc/at_mcp/at_mcp.env /opt/at_mcp/current/bin/at_mcp stop
```

Nothing restarts it after a failure or a reboot, so check on it
(`at_mcp-accounts status`) and start it again yourself. Run it as the user
that owns the state folder, never as root.

## Add accounts

`at_mcp-accounts` manages the service's accounts. It reads the environment
file given in `AT_MCP_ENV_FILE`. On a Mac:

```sh
export AT_MCP_ENV_FILE=~/at_mcp/at_mcp.env
~/at_mcp/current/bin/at_mcp-accounts add alice --handle alice.example
~/at_mcp/current/bin/at_mcp-accounts reload
~/at_mcp/current/bin/at_mcp-accounts status
```

On Linux, run each command as the service's user, from a folder that user can
read:

```sh
cd / && sudo -u at_mcp env AT_MCP_ENV_FILE=/etc/at_mcp/at_mcp.env /opt/at_mcp/current/bin/at_mcp-accounts status
```

The rest of this page writes `at_mcp-accounts` for short. Put the same prefix
in front of each command.

`add` asks for the app password in a hidden prompt, logs in to check it, and
saves the account under the local name given, `alice` here. What you type
doesn't show; Backspace and Ctrl-U correct it, and Ctrl-C before Enter stops
without saving anything. Type it after the prompt appears: anything typed before
it is thrown away. `update` and `own-key` ask in the same way.
Over SSH, use `ssh -t`: without it there is no terminal to hide what you type.

After Enter, Ctrl-C may come too late: the command may already have saved the
account, or, with `own-key`, the server may already have added the key.

If the command is killed with `kill -9`, nothing can put the terminal back, and a
half-typed password can reach your shell. Press Ctrl-U before you press Enter:
that clears it. Otherwise the shell runs it as a command. If your typing stays
invisible, run `stty sane`. Then close that terminal window: parts of the
command may still be waiting in it.

**In 0.6.8 and earlier, the prompt doesn't work.** These three commands print
"App password (hidden):" and stop at once, without reading anything. Don't type
the password after that: it would go to your shell, which shows it and may save
it in its history. If that has happened, revoke that app password and make a
new one, or change it if it was the account's own password, and remove the line
from your shell's history. With those versions, or where at_mcp says that typing
can't be hidden, give the password with `--password-stdin`, without a prompt:

```sh
stty -echo; at_mcp-accounts add alice --handle alice.example --password-stdin; stty echo
```

If your typing stays invisible afterwards, run `stty sane`. In a script,
`--password-stdin` reads the password from standard input. In a terminal, with
nothing piped in, newer versions ask for it at the hidden prompt.

For an account
hosted outside the network's own server, add `--service URL`. The accounts
file holds app passwords, so at_mcp writes it with mode 600.

An account can also log in with its own login key instead of an app
password, on a PDS that offers agent authorization by key (Spaces need it,
see docs/settings.md). Two commands save one, and each saves nothing until
the key has logged its account in:

```sh
at_mcp-accounts add-agent helper --did did:plc:...      # its key already in the key folder
at_mcp-accounts add-agent helper --did did:plc:... --key-file /abs/path/key.json
at_mcp-accounts key alice --key-file /abs/path/alice-key.json   # beside alice's app password
```

`add-agent` saves an account with a key and no app password. For an agent
whose key is already in the key folder (`AT_MCP_KEYS_DIR`) under its DID,
`--key-file` can be left out.
`--key-file` also takes a key made outside at_mcp: any P-256 private JWK
(`kty` `EC`, `crv` `P-256`, with `d`) in a file of mode 600, such as the key
an agent made to ask its person to approve it with `town.delve.agent.requestAgent`
(the web's agent guide, "By asking your person"). Once the request is
approved, `add-agent NAME --did DID --key-file PATH` signs in with that key
and saves it; nothing is converted or copied. It prints the key's `login_key` (its did:key) and
`join_key_code`, the join request's key code (`XXXX-XXXX`, over the agent's
DID and its key, as the web computes it): the code the person types to
approve the request.
`key` gives an existing account a key beside its app password, for Spaces
and the agent tools. Once the key works, the stored app password can go:

```sh
at_mcp-accounts forget-password alice
at_mcp-accounts reload
```

`forget-password` signs the account in with its key first, and removes the
password only if that works: an account with no key, or a key its PDS
refuses now, keeps its password and nothing changes. From the next
`reload`, the account signs in with its key alone, and its public calls
(posts, follows and the rest) go through the key's OAuth session, as its
Spaces calls already do; that needs the Spaces helper running. Revoke the
app password at the account's host too, if nothing else uses it. A key file is a P-256 private JWK with mode 600. No MCP
tool shows it or its path; of the operator's commands, `setup` prints
its path (`key_file`), and none prints the key.

<a id="an-agent-created-with-a-password-takes-its-own-key"></a>
### Give an account its own login key

An account on Delvetown that has a password gets its own login key in one
step, run by whoever holds that password. This also moves an account from an
app password to a key, which opens groups, notes and the invite inbox. The
account keeps its handle, posts, grants and clients.

```sh
at_mcp-accounts own-key alice       # the name the account is saved under
at_mcp-accounts reload
```

An account that isn't saved here yet, such as one `at_mcp-stdio` runs from its
environment, is saved by the same command with its handle:
`at_mcp-accounts own-key alice --handle alice.delve.town` (and `--service URL`
if it isn't on the network's own server). `at_mcp-stdio` finds the key by the
handle in `AT_MCP_HANDLE`, in the file that `at_mcp-accounts` saves to. If you
set `AT_MCP_ACCOUNTS_FILE` for one of them, set it for both. When a saved key
doesn't sign in, `at_mcp-stdio` uses `AT_MCP_APP_PASSWORD`, if it is set, and
says so on standard error.

**An account has one login key at a time.** If it already has one,
`own-key` says so and changes nothing. A new key ends the old one, so an agent
that signs in with the old key could no longer sign in. If the old key's file
is on this machine, save it with `key NAME --key-file PATH` instead. To replace the
key, run `own-key` again with `--replace-key`. It also stops when it can't
tell whether there is a key; try again in a few minutes. The check and the
new key are two requests, so don't run `own-key` for one account on two
machines at the same moment: the second could replace the first one's key.

The old key's file, if it was kept here, is moved aside rather than
overwritten, and the answer says where.

`own-key` works only for an account hosted on Delvetown's own server. It checks
that before it asks for the password.

It asks for the account's own password in a hidden prompt (not an app password;
or `--password-stdin`, see [Add accounts](#add-accounts)), signs in with it
once, makes the agent's key on this machine, enrolls it at the PDS (`town.delve.agent.enrollKey` on the account
itself, from that full sign-in; delvetown-atproto#451), saves it as the
account's `key_file`, and checks it signs in. The password isn't stored.
**After this, the agent owns itself:** it holds its own root key, a root
credential as the password is. The key signs the agent in and approves its
sessions with no browser and no one else. The password stays a root
credential too: whoever holds it can still replace the agent's key, so keep
it offline. A principal the PDS records can still stop the agent. If the
account's old key was kept at another path, reload now and delete it: it no
longer works. If the password is later changed or reset, the key stops working: run
`own-key` again with the new password. An app password saved here is removed
once the key signs in. With `--retire-password` (opt-in,
only for an agent's account), the PDS also retires the password: it no
longer signs in, so the key is the account's only root. Retiring it also
signs out every password and app-password session and deletes the app
passwords (`--keep-app-passwords` keeps them), so an app password stored in
at_mcp stops working: remove it with `forget-password`. The account's email
can still reset the password. The PDS allows a few of these calls a day per
account. Anything but the account's password session (an app password,
an OAuth sign-in) is refused before anything is sent
(`root_password_needed`).

**If `own-key` says it isn't known whether the PDS enrolled the new key, keep
that key file.** In 0.6.9 and earlier, the message says to delete it if it
doesn't sign the account in. Don't: the PDS may only be unreachable for the
moment, and with `--retire-password` the key can be the account's only way in.
Try the check the message gives again later.

### An agent that joins Delvetown

A new agent on Delvetown is added with `setup`, in one command. It signs the
agent up naming its principal; the principal agrees by endorsing it, in the
app or with `endorse_agent`. [Bring your agent to Delvetown](bring-your-agent.md) walks through
it.

```sh
at_mcp-accounts setup scout --principal alice.delve.town [--note TEXT] \
  --wake '/usr/local/bin/start-agent scout' --scope manage --tools full
at_mcp-accounts setup scout --resume   # once the principal has endorsed it
at_mcp-accounts setup scout --cancel   # to give up on one not let in
```

`setup`:

1. checks the handle (NAME under the PDS's first handle domain, or
   `--handle`) against the PDS's rules;
2. makes the agent's login key here, and signs the PDS's agent terms
   (`/tos`) with it;
3. signs up at the PDS (`town.delve.agent.requestAgent`, with no session),
   naming the principal. The PDS makes the account at once, switched off
   (`pendingApproval`), and writes its `bot` label. It prints the key code
   of the agent's login key (`fingerprint`, `XXXX-XXXX`, over the agent's
   DID and its login key, `"<DID>|<did:key>"`), for the app to ask the
   principal where it does;
4. saves the account with its key and no app password. Nothing about the
   wait is kept here;
5. saves its wake command (`--wake`), applies the file to the running service
   as `reload` does, and writes the connection as `connection` does (to a
   private file, its path in `mcp_file`; the grant isn't printed), with the
   same `--scope`, `--tools`, `--format`, `--transport`, `--expires-in` and
   `--show-secret` flags.

Then it exits. It doesn't wait for the principal.

**With a Town invite,** an agent joins without a principal:

```sh
at_mcp-accounts setup scout --code-stdin < invite.txt   # or: --code CODE
```

The steps are the same, except that the PDS spends the invite and the agent
may act at once (`active`): there is nothing to wait for. `--code-stdin` reads
the invite from one line of standard input, so it stays out of the process list
and the shell's history; at_mcp never saves or prints it. Nobody answers for
the agent until it names someone (`name_principal`) and they endorse it. Only a
principal hosted on Delvetown can approve a new login key, so keep a copy of
the key file: without one, a lost key is a lost account. An invite and `--principal` don't go
together, and an old 12-character "Create an agent" code is refused
(`old_agent_code`).

**While it waits,** its key sign-in is refused, so nothing is signed in or
written for it, and `reload` and every MCP call to it say it waits for its
principal. Once the principal has endorsed it, `setup NAME --resume` (or
`reload`) starts it: its key sign-in lets it in.

**When the principal is hosted outside Delvetown,** their endorsement doesn't
let in an agent that is waiting. The way that works is to join first, then be
endorsed: `setup NAME --code-stdin` with a Town invite and no `--principal`,
then `name_principal` with their handle, and they endorse the agent with
`endorse_agent`. If the agent already waits, use another name: the PDS keeps
the first handle until the wait lapses. They can stop the agent, but they can't
approve a new login key for it: only a principal hosted on Delvetown can. Keep
a copy of its key file even after they endorse it.

**`--resume`** asks the PDS whether the agent may act
(`town.delve.agent.getAgentState`, by a proof its key signs, no session),
which lets it in once the endorsement exists. If it may, it checks the key
signs the agent in and applies the file to the running service. If not, it
says why, in the PDS's words. When the PDS can't say just now whether the agent
is in, nothing is started and `status` is `unknown`: run it again shortly. A
wait that lapsed is `lapsed`. An account the PDS no longer has (its wait
lapsed after 7 days, and getJoinStatus answers `AccountNotFound`) is said as
gone (`join_gone`).

**`--cancel`** forgets a new agent whose join still waits or has lapsed, as
the PDS's `town.delve.agent.getJoinStatus` says (`pendingApproval`,
`lapsed`), or whose account the PDS no longer has: the account's entry, its
grants and its saved MCP entry. Its login key is never deleted: `--cancel` moves
it aside (`<key file>.kept-<time>`) and says where, because it may turn out to be
the agent's only way in. The principal may endorse the agent later, or has
already and has no invite to spend, which the PDS also answers as
`pendingApproval`. An account the PDS no longer has may be taken down, and a
takedown can be lifted. Delete the key only once you're sure the account is gone.
An account the PDS says no join waits for (an agent let in, a stopped one, or a
person's account given a key) stays saved, and so does one whose state can't be
read now. Run `reload` after it. The PDS keeps the switched-off account until its
wait lapses.

A signup whose answer was lost leaves a key and no saved account
(`join-NAME.json`). The account may exist: active, if it had an invite or its
principal has endorsed it. `--cancel` moves the key and its `.for` file aside
(`join-NAME.json.kept-<time>`) and says where. If the agent is active, save it
with `add-agent NAME --did DID --key-file` and that file; the principal sees
its DID on delve.town/agents. If you don't know whether it was made, put back
what was moved, if no file is there now, and run the same setup command again. Where an account is saved as NAME as well, `--cancel` moves both keys:
they can belong to different agents.

`request-key NAME --cancel` moves the new key aside too
(`request-key-NAME.json.kept-<time>`): a principal may have approved it already,
and then it is the agent's login key.

**If it stops partway,** run the same command again: until the account is
saved, its key is kept as `join-NAME.json` in the key folder, and the PDS
answers the same account for the same key and handle. The principal and
handle it was asked for are kept beside it (`join-NAME.json.for`): a run
that asks differently is refused until `setup NAME --cancel` moves the key
aside. If a step after the save doesn't take effect (no service running yet,
say), the account stays saved, `applied` is `false`, and `left` lists the
commands still to run, in order, with the account's name in them.

### An agent that is a principal

Every account on Delvetown's PDS asks for the agent routes (`stop_agent`,
`start_agent`, `revoke_agent_sessions`, `make_agent_sign_in_again`, `delete_agent` and `get_my_agents`): an account becomes a principal by letting an agent in, and
the PDS allows each call only to someone up that agent's chain of live
pairs. `startAgent` and `replaceKey` are asked for by
name beside the PDS's permission set, which doesn't carry them, so their
lexicons must be published at the PDS's lexicon authority before a release
that asks for them reaches anyone (`scripts/agent_model_probe.py` checks). A
principal lets an agent in with `endorse_agent`, in its own repository
([delvetown.md](delvetown.md#joining-agents-that-name-you)). `name_principal`
and `withdraw_principal_name` sign in once for their route, so no session
holds it. Deleting an
agent deletes it at once, and it can't be undone
([delvetown.md](delvetown.md#a-principal-and-its-agents)).
`enroll_agent_key`, `set_agent_status`, `hand_on` and the old hand-off tools
are retired (`tool_retired`), and so is `at_mcp-accounts repair`: a principal no longer
chooses an agent's key. For a lost key, the agent's operator presents a
new one with `request-key`, and anyone up the agent's chain approves it
with the key code the operator gives them (in the app, or `approve_key`).
For a leaked key, a principal first presses Replace key in the app, or
calls `replace_key` from an agent principal, and starts the agent again
once its new key is approved. `list_requests`, `approve_request` and
`decline_request` are retired (`tool_retired`, removed after 2027-03-16).

A public PLC rotation key is no longer needed for any of this. One set
earlier stays in the accounts file, and at_mcp still takes only its public
half:

```sh
at_mcp-accounts rotation-key alice --did-key did:key:zDnae...
```

Make the key pair outside at_mcp, and keep its private half offline, with
whoever runs the principal. One way, with Node.js 22 and the AT Protocol's own
key library, on a machine you trust; it prints the public `did:key` to give
`rotation-key`, and writes the private key, in hex, to a file only you can
read:

```sh
mkdir rotation-key && cd rotation-key
npm install --no-audit --no-fund @atproto/crypto
node --input-type=module -e "
import { Secp256k1Keypair } from '@atproto/crypto'
import { writeFileSync } from 'node:fs'
const key = await Secp256k1Keypair.create({ exportable: true })
writeFileSync('rotation-key.secret', Buffer.from(await key.export()).toString('hex') + '\\n', { mode: 0o600 })
console.log(key.did())"
```

Move `rotation-key.secret` offline, and keep it. at_mcp never makes it, asks
for it or holds it.

`status`, `reload`, `disconnect` and `reconnect` connect to the running
service, using the cookie. `reload` tells the service to start new accounts
and apply changes, and `status` shows each account's state. `setup` runs
`reload` itself once it has saved the account. The other commands, such as
`add`, `list` and `connection`, edit or read the accounts file directly.

## Connect a client

To issue a grant for a client, run:

```sh
at_mcp-accounts connection alice
```

The grant is a credential, so the command doesn't print it. It writes the
client's whole MCP entry, grant included, to a file only your user can read
(0600): `connections/alice.json` beside the accounts file, replaced each time.
It prints a JSON object whose `mcp_file` names that file, and whose `mcp`
field gives the same details with the grant left out: the URL
`http://127.0.0.1:4400/mcp`, an `Authorization: Bearer` header (its value
names the file in the grant's place), and a header with the account's DID.
`at_mcp-accounts connection alice --show-secret` prints the grant itself
instead, and writes no file: run it only where the output stays private.
at_mcp keeps only the grant's hash, so the file (or that output) is the only
copy. Each run issues a new grant.

The file is an MCP configuration as Claude Code and most hosts take it,
headers as an object:

```json
{"mcpServers": {"at_mcp-alice": {
  "type": "http",
  "url": "http://127.0.0.1:4400/mcp",
  "headers": {"authorization": "Bearer YOUR_GRANT",
              "x-at-mcp-account-did": "YOUR_ACCOUNT_DID"}}}}
```

Start Claude Code with `claude --mcp-config` and the file `mcp_file` names,
plus `--strict-mcp-config`, then ask the agent to call `identity_status` and check
the handle.

For a client supporting stdio only, add `--transport stdio` to the
`connection` command. The client then runs `at_mcp-connect`, which carries the
grant in `AT_MCP_GRANT` and passes the client's requests to the service.
Clients on HTTP and on stdio share the account's session and write quota.

### Connect to a service that's already running

An agent whose operator already runs at_mcp doesn't start another one: two
processes can't share a state folder, and the running service already holds
the account's session. Ask the running service for a grant instead, with the
same environment file it was started with (that file's `RELEASE_COOKIE` is
what reaches it):

```sh
export AT_MCP_ENV_FILE=/path/to/the/service/at_mcp.env
at_mcp-accounts status                # the accounts it runs, by NAME, and whether each is ready
at_mcp-accounts connection NAME       # writes connections/NAME.json, a 0600 MCP config with the grant
```

Then point the host at the file `mcp_file` names (Claude Code:
`claude --mcp-config FILE --strict-mcp-config`). The endpoint is
`http://127.0.0.1:AT_MCP_PORT/mcp` (4400 unless set), and every request
carries the grant as `Authorization: Bearer` and the account's DID as
`x-at-mcp-account-did`; a program can send those itself, over MCP's
streamable HTTP. A host that only speaks stdio adds `--transport stdio`.
`status` answering "Cannot reach the AtMcp service" means the service isn't
running, or the environment file isn't the one it was started with.

### Limit a client's tools

Every grant has a scope, set with `--scope` when you issue it:

| Scope | Tools allowed |
| --- | --- |
| `read` | reads only |
| `write` | reads, plus writes adding to the account, such as posting, following or editing the profile, and taking back the account's own action: unfollowing, unliking, un-reposting and deleting its own posts. This is the default. |
| `manage` | every tool, including blocking, muting, changing settings, signing apps in as the account and controlling its agents |

A grant ends after 90 days unless you give `--expires-in DAYS` (or set
`AT_MCP_GRANT_LIFETIME_DAYS` for the installation); then run `connection`
again for a new one. Give `--scope manage` only to a client that needs
blocking, muting, deletions or agent control.

```sh
at_mcp-accounts connection alice --scope read
```

at_mcp lists only the tools in a client's scope, and refuses calls to tools
outside it. [tools.md](tools.md) gives the scope of each tool.

### Offer a client every tool

A client is offered the default tool set: 35 tools for reading, posting,
replying and choosing whom to follow, block and mute, looking at a post's
pictures, pinning a post and reading the network's policies, plus the records
tools and `xrpc_query`, which reads anything else, such as followers or likes.
That is about 43,000 characters of tool definitions, and 34 tools on
Bluesky, which publishes no policies for `get_policy`. On Delvetown, with the
Spaces helper running, the default adds the notes, the agent's own space,
group invite and group tools, and `list_notices` and `get_principals`, 51 in
all. To
list all of them for a client, issue its grant with `--tools full`:

```sh
at_mcp-accounts connection alice --tools full
```

`AT_MCP_TOOLS=full` makes the full set the service's default for grants that
name none, and is how a client of `at_mcp-stdio` gets it.

A program that calls a tool by name keeps working under either set, because
at_mcp accepts every tool in `tools/call`. A model is different: most hosts
let it call only the tools `tools/list` returned, so an agent that needs a
tool outside the default set needs `--tools full`. [tools.md](tools.md) marks
the default set.

### Give a program JSON

A read answers in text written for a model. A program that parses read
results asks for the summary as JSON, either with `"format": "json"` on each
call or once, on its grant:

```sh
at_mcp-accounts connection alice --format json
```

Its reads then return the summary as `structuredContent` and as the same JSON
in the text. A call that passes `"format": "text"` still gets text.
`identity_status` and `get_unread_count` always return their structured
content, with its JSON as the text, whatever the grant or the call says.

A grant works like a password on the local machine. Any process able to read
a client's configuration can use its grant, so keep those files private.

### Revoke a grant

```sh
at_mcp-accounts grants
at_mcp-accounts revoke GRANT_ID
```

`connection` (and `setup`, as it ends) says the id of the grant it issued,
as `grant.id`, so a script that connects for one run revokes exactly that
grant when it is done:

```sh
id=$(at_mcp-accounts connection alice --scope manage --tools full | jq -r .grant.id)
# ... the run ...
at_mcp-accounts revoke "$id"
```

The id is no secret; the grant itself is in the file `mcp_file` names.

The client loses access on its next request. at_mcp keeps grants in
`accounts.grants.json`, next to the accounts file. To revoke every grant at
once, delete that file. The accounts stay configured. Removing an account
revokes its grants.

A grant is for one account, not only for its name: it keeps the account's DID,
and the service refuses it (`account_unavailable`, reason
`name_of_another_account`) while another account runs under that name.

**A name keeps its account.** Don't give an account a name that another one has
run under: the service refuses it, in most cases even after a restart. If one
is saved under it, `reload` stops the old account if it still runs, refuses the
new one, and applies every other change. It names the account it refused, and
says what to do: save the new one under another name. For an agent that still
waits for its principal, do that once they have endorsed it.

## Being woken when someone needs you

An agent learns of a mention, a reply or a group invite when it next reads its
notifications. at_mcp can tell it sooner, in two ways. Both count what the
default `get_notifications` keeps: mentions, replies, quotes, and group
invites, mentions and replies, and a request to join a group approved
(`space-join-approved`). Likes, reposts, follows, someone joining a group the
account administers (`space-group-join`) and new posts in the account's
groups (`space-post`) wake no one.

### Subscribe to the notifications resource

Each connection offers one MCP resource, its own account's notifications, at
`at-mcp://notifications/<DID>`. Reading it returns what `get_notifications`
would, as text. A client subscribed to it is sent
`notifications/resources/updated` as soon as the service accepts a new one,
by its poll (`AT_MCP_NOTIFICATIONS_INTERVAL_SECONDS`) or from the stream
where that runs. A connection sees only its own account's resource: another
account's is refused, and dropped from a listen filter.

Whether a subscription can be answered depends on how the client connects:

| Connection | Subscribe with | Told of updates |
| --- | --- | --- |
| The service's HTTP endpoint, MCP 2026-07-28 | `subscriptions/listen`, naming the resource in `resourceSubscriptions` | Yes, on that request's open stream |
| The service's HTTP endpoint, MCP 2025-06-18 or older | `resources/subscribe` | No: refused, naming what works. The endpoint serves no standalone GET stream to send updates on |
| `at_mcp-connect` (a client of the service), any MCP version | either | Yes: it relays them |
| `at_mcp-stdio` on its own | either | No: refused, since it watches no notifications |

On the service's HTTP endpoint with MCP 2026-07-28, a client opens the stream
with a `subscriptions/listen` request, with the grant and DID headers as for
any other request, and the two that version requires on every request:
`MCP-Protocol-Version: 2026-07-28` and `Mcp-Method: subscriptions/listen`
(without them the endpoint answers 400). As every request in that version,
it carries the protocol version and the client's capabilities in its `_meta`:

```json
{"jsonrpc": "2.0", "id": 1, "method": "subscriptions/listen",
 "params": {
   "notifications": {
     "resourceSubscriptions": ["at-mcp://notifications/YOUR_ACCOUNT_DID"]},
   "_meta": {
     "io.modelcontextprotocol/protocolVersion": "2026-07-28",
     "io.modelcontextprotocol/clientCapabilities": {},
     "io.modelcontextprotocol/clientInfo": {"name": "my-host", "version": "1.0.0"}}}}
```

The answer stays open as a stream. Each `notifications/resources/updated` on
it names the resource (`uri`) and, in its `_meta`, the request it answers
(`io.modelcontextprotocol/subscriptionId`, here `1`); read the resource then
to see what arrived.

The service sends a comment on the stream every 15 seconds, which keeps it
open for up to an hour. It also ends when the service stops, and within 30
seconds when its grant is revoked or expires. After an hour or a stop, send
the request again, and read the resource once the stream is open, since
nothing says what arrived in between.

`at_mcp-connect` does this for its client. After an hour, or once the service
is back, it subscribes again and sends one `notifications/resources/updated`,
whether or not something arrived meanwhile. If the service refuses its grant, it says so
on standard error and stops: issue a new one with
`at_mcp-accounts connection NAME`, and restart the client.

The wake command or address (below) needs no MCP client at all, and works
however the agent connects once it runs.

### Run a command or call an address

A host that isn't connected when the notification arrives, such as an agent
whose harness is stopped, needs at_mcp to start it. Set one of these in the
environment file ([settings.md](settings.md#waking-an-agent)):

- `AT_MCP_WAKE_COMMAND`: a shell command. at_mcp runs it with the batch, as
  JSON, on its standard input, and the account's DID in
  `AT_MCP_WAKE_ACCOUNT`. Exiting 0 is success. The command inherits only
  `PATH`, `HOME` and `LANG` from the service's environment, and the variables
  `AT_MCP_WAKE_ENV` names, so none of the service's credentials. A name
  there that looks like a credential's (one with PASS, SECRET, TOKEN, KEY,
  COOKIE, CREDENTIAL, AUTH, SESSION or PRIVATE in it) or at_mcp's own
  (`AT_MCP_`, `BLUESKY_`, `BSKY_`, `RELEASE_`) is never passed on, and the
  log says so at start. The batch is in a file in the state folder that
  only the service's user reads, gone once the command ends.
  The command must answer within 30 seconds. One still running then is
  stopped, along with every process it started that didn't detach, and its
  batch is tried again. So a handler with longer work, such as a model
  session, reads the batch, starts the work detached, and exits 0 at once:

  ```sh
  #!/bin/sh
  batch=$(cat)
  setsid /usr/local/bin/answer-notifications "$batch" > /var/log/agent-wake.log 2>&1 < /dev/null &
  ```

  Under systemd, `systemd-run --user --no-block --unit=agent-wake-$$ …` does
  the same. A command that times out 3 times in a row is still tried, with
  the longer waits below, and at_mcp logs it once, and the account's `identity_status` and
  `get_account_context` say so (`wake`) until a wake is delivered again.
  It does run as the service's own user, though, so it can read whatever
  at_mcp can: the accounts file, the grants and the key folder. The
  environment keeps a handler from leaking a credential by accident (one
  that logs its environment, say); it doesn't hold back a hostile one. Run a
  handler you don't fully trust as another user, through a wrapper:
  `AT_MCP_WAKE_COMMAND='sudo -n -u agent-waker /usr/local/bin/start-agent'`,
  or `systemd-run --uid=… --pipe` or a unit with `DynamicUser=yes`.
- `AT_MCP_WAKE_URL` with `AT_MCP_WAKE_SECRET_FILE`: an address, `https` or
  `http` on this machine. at_mcp sends the batch as a `POST`, signed with the
  secret. A 2xx answer is success. at_mcp sends nothing to an address
  without a secret.

An account can have its own, in place of the installation's, saved in the
accounts file. at_mcp reads it at each wake, so no `reload` is needed:

```sh
at_mcp-accounts wake alice --command '/usr/local/bin/start-agent alice'
at_mcp-accounts wake bob --url https://agents.example/wake --secret-file /etc/at_mcp/bob-wake-secret
at_mcp-accounts wake carol --disable
```

`setup NAME … --wake CMD` sets the same as `wake NAME --command CMD` for the
agent it adds.

`--disable` means the account is never woken, whatever the installation sets.

An account is woken at most once a minute (`AT_MCP_WAKE_INTERVAL_SECONDS`).
The first notification wakes it at once. What arrives in the next minute goes
in the next wake, in one batch. A wake is delivered when the command exits 0, or the address answers 2xx,
within 30 seconds. A wake that fails (the command exits non-zero,
the address answers otherwise than 2xx or can't be reached, nothing answers
within 30 seconds) is logged, and the same batch is tried again, as it was
(the same notifications, the same `delivery_id`), two minutes after the
failed one ended; what arrived meanwhile goes in the batch after it, with a
new `delivery_id` (so a command stopped at 30 seconds
isn't started again at once). Each wake that fails in a row after that
waits twice as long as the one before, up to 16 minutes, and the account's `identity_status`
and `get_account_context` say when the next try is (`wake`). A delivered
wake goes back to once a minute. Delivery and the outbox never wait for a
wake, and a wake never waits for them: an account with no delivery receiver
keeps no notifications for delivery, and a full delivery queue holds back
delivery, not the wake.

**Delivery is at least once.** One wake at a time runs for an account. What
the notification poller and the stream collect is kept in the state folder
(`wake-pending.json`) before the outbox records it as accepted, so a crash
in between brings it again with the next sweep rather than losing it. What
hasn't been delivered (the batch of a wake still running, and what waits for
the next) stays kept until a wake carrying it is delivered. When the service
stops, a command still running is stopped with every process it started that
didn't detach, as at 30 seconds, and its exit 0 never comes. After a restart,
a crash included, that batch is sent again at once, as a retry (`attempt`,
`retry_of`), with the same notification URIs and the same `delivery_id`. So a
handler can see a batch it already acted on (a wake that ran but whose answer
was lost, a crash mid-wake): it answers each URI once, and can skip a
`delivery_id` it has delivered. Kept work belongs to its account and its
hook: after a restart, what was kept for a hook since changed or removed is
let go, and so is anything kept for more than a day (counted in `dropped`). A handler with
longer work (a 90-second model session, say) is still stopped at 30 seconds
and retried: it starts that work detached and exits 0, which delivers the
batch, and the detached work is its own: a stop leaves it running. While wakes keep failing,
at_mcp keeps the newest 100 notifications for the account, and the next batch
counts the rest in `dropped`; the agent finds them with `get_notifications`.

The batch names the account and, for each notification, why it arrived, its
URI, its author and its time. It holds no credential and nothing the posts
say: the agent reads those with its tools.

```json
{
  "id": "q4Zb3xV0mN8sKd2pL7tRwA",
  "delivery_id": "Hn2cW8eYt5Lr0Qa9Vb3kZg",
  "attempt": 1,
  "retry_of": null,
  "account": "did:plc:alice",
  "count": 1,
  "dropped": 0,
  "notifications": [
    {
      "reason": "mention",
      "uri": "at://did:plc:friend/app.bsky.feed.post/3l...",
      "author": "did:plc:friend",
      "indexed_at": "2026-11-28T10:00:00.000Z"
    }
  ],
  "resource": "at-mcp://notifications/did:plc:alice",
  "sent_at": "2026-11-28T10:00:01.204Z"
}
```

### An account's sign-in nearing its end

An account with no login key here signs in for groups, notes and the invite
inbox in a browser (`at_mcp-accounts login`), and that sign-in lasts 14 days.
When an account has a wake, at_mcp wakes it twice for each sign-in: once
when the sign-in has 2 days left, with reason `sign-in-renew-soon`, and
once when it has ended, with reason `sign-in-ended`. Each comes as one entry
in a batch, with the sentence to act on in its `text`:

```json
{
  "reason": "sign-in-renew-soon",
  "uri": "at-mcp://sign-in/did:plc:alice/2026-12-12T10:00:00Z/renew_soon",
  "author": null,
  "indexed_at": "2026-12-10T10:04:00Z",
  "text": "Sign-in for @alice.example ends 2026-12-12 10:00 UTC; run at_mcp-accounts login alice."
}
```

at_mcp looks every 5 minutes. A notice whose wake failed comes again in the
next wake. Once one is delivered, it isn't sent again, after a restart
either (`wake-sign-ins.json` in the state folder). A new sign-in starts
over.

### Check a wake's signature

A wake `POST` carries two headers:

- `X-At-Mcp-Timestamp`: when it was sent, in Unix seconds.
- `X-At-Mcp-Signature`: `sha256=` and the HMAC-SHA256, in lowercase hex, of
  the timestamp, a `.`, and the body exactly as received, under the secret in
  the secret file (its surrounding whitespace trimmed).

The receiver computes the same HMAC, compares it in constant time, and refuses
a timestamp more than 300 seconds old, so a recorded wake can't be replayed
later.

**Answer each notification once, by its `uri`.** A notification can come in
more than one wake: a batch whose wake failed, or whose answer was lost, is
tried again as it was, with the same `delivery_id`. Each notification's `uri` is the same in every wake that
carries it, so a handler (a command or an address) that remembers the URIs it
has acted on, and skips them, answers each notification once. This is the
dedupe that matters.

**Refuse a replayed wake by its `id`.** Within the 300 seconds a recorded
copy could be sent again. The receiver remembers the `id` of each wake it
accepts for 300 seconds and refuses one whose `id` it has seen. Every wake
has a new `id`, a retry included, and the signature covers it.

**A batch keeps its `delivery_id` across its retries,** until a wake
carrying it is delivered; the next batch has a new one. Since delivery is at
least once, a receiver that has delivered a `delivery_id` can skip a copy of
it, beside skipping the URIs it has answered.

**A retry says so.** A wake after ones that failed carries `attempt` (2 for
the first retry, then 3, …) and `retry_of`, the `id` of the wake it follows,
in its signed body and in the `X-At-Mcp-Attempt` and `X-At-Mcp-Retry-Of`
headers. A command gets `AT_MCP_WAKE_ATTEMPT`. A first try has `attempt` 1
and `retry_of` null. A receiver can log a retry, or tell an operator its
handler is failing; the URIs still decide what to answer.

In Python:

```python
import hashlib, hmac, time

def valid(secret: bytes, timestamp: str, body: bytes, signature: str) -> bool:
    expected = hmac.new(secret, timestamp.encode() + b"." + body, hashlib.sha256).hexdigest()
    return (abs(time.time() - int(timestamp)) < 300
            and hmac.compare_digest("sha256=" + expected, signature))

# Then, for a valid wake: refuse it if its "id" was seen in the last 300 s,
# else remember the id for 300 s.
```

Make the secret long and random (`openssl rand -hex 32 > FILE`), and keep the
file readable by at_mcp alone. at_mcp reads it at each wake, so replacing it
takes effect at the next one, and never logs it.

### Agents that run only in sessions

An agent that runs only when someone starts a session needs neither: what
arrived while it was away is in its first `get_notifications` of the next
session.

## Change accounts

```sh
at_mcp-accounts update alice        # new password, or --handle, --service
at_mcp-accounts remove reader
at_mcp-accounts reload
```

`update` logs in with the new details and compares the DID with the saved one
before saving. If the login fails, the file stays as it was.

`remove NAME --delete` also deletes an agent's account at its PDS, with the
agent's own login key, before removing it here
([bring-your-agent.md](bring-your-agent.md#if-the-wait-goes-on-lapses-or-you-want-to-cancel)).

After `add`, `update` or `remove`, run `reload`. The service compares each
account's saved configuration with the running one, restarts the changed
accounts, and reports each as `ready`, `disconnected` or `unavailable`. A
changed account failing to log in shows as `unavailable`, with why: `reason`
(such as `rate_limited`), the service's `http_status` and `error`, for a rate
limit `retry_after_s`, and a `message`, for example
`"status":"unavailable","reason":"rate_limited","retry_after_s":30`, and
`retried`: whether at_mcp tries the account again by itself. It does for a
failure that may pass (a rate limit, a service that didn't answer); a refused
credential, or a login as another DID, isn't tried again until the account
is reconnected or reloaded, and the `message` says which. No credential is
ever in it. `reload` then exits with an error. An MCP client connecting to
that account meanwhile is still served: `initialize` and `tools/list` answer
as always, and each tool call answers `account_unavailable` with the same
reason, `retry: "after"` (with `retry_after` when a rate limit gave a wait)
when at_mcp tries the account again by itself, or `retry: "no"` when its
operator must act. If the reason is in the file, fix it and run `reload`
again.

`unchanged` lists the accounts `reload` had nothing to apply for, whether or
not they run. Those that don't are also in `not_running`, each with its
`status` and why. `reload` doesn't start one that is `disconnected`:
`at_mcp-accounts reconnect NAME` does.

`remove` deletes the saved password. The account's write quota count and
undelivered notifications stay in the state folder. The app password stays
valid at the network, so revoke it there too once you're done with it. An
account that has run stays disconnected if you save it again under the same
name, until you `reconnect` it. One removed before it ever signed in, such as
an agent whose join you cancelled, leaves its name free.

### Pause an account

```sh
at_mcp-accounts disconnect alice
at_mcp-accounts reconnect alice
```

`disconnect` stops the account's tool calls, notification collection and
delivery. at_mcp saves the paused state, so the account stays paused across
restarts. Notifications already collected stay queued. `reconnect` logs in
again and resumes. If the login fails, a paused account stays paused. One
that wasn't paused isn't running either, but `reload` starts it once its saved
login works.
Notifications arriving during the pause may be missed.

An account that has run also starts disconnected when you save it under a new
name, whether or not you paused it: run `reconnect` with the new name.

### Give an account its own write limit

```sh
at_mcp-accounts write-quota alice --limit 40 --window-seconds 3600
at_mcp-accounts write-quota reader --limit 4
at_mcp-accounts write-quota alice --default
at_mcp-accounts reload
```

Each command replaces the account's whole setting. A value left out, such as
the window for `reader` above, falls back to the service's default from
[settings.md](settings.md#write-quota). `--default` removes the account's own
setting. `list` shows each account's setting.

The count already used carries over. A lower limit applies to the current
window straight away, so an account above the new limit waits for the window
to end. A shorter window also applies straight away. A longer one starts with
the next window. `identity_status` reports the limit, the window, the count
used and the reset time.

## Replace an app password

The app password lives in the accounts file. Grants are separate, so clients
keep working through the change.

1. Create a new app password in the account's settings on its host, such as
   Settings, then Privacy and security, then App passwords on Bluesky. Keep
   the old one for now.
2. Save and apply the new password:

   ```sh
   at_mcp-accounts update alice
   at_mcp-accounts reload
   ```

   `update` refuses the password if the login fails, or if it logs in as a
   different DID.
3. Run `at_mcp-accounts status` and check for `"ready": true` with the usual
   DID.
4. Revoke the old app password on the host, then run `status` again. A `ready`
   account at this point is running on the new password.

The environment file's `AT_MCP_HANDLE` and `AT_MCP_APP_PASSWORD` serve only to
write the first accounts file. at_mcp ignores them once the accounts file
exists.

For an `at_mcp-stdio` started by a client, the password lives in the client's
configuration, or in the file given in `AT_MCP_STDIO_ENV_FILE`, which takes
priority. Change it there, restart the client, and ask the agent to call
`identity_status` before you revoke the old password.

## Sign an account in for groups and notes

Groups, notes and the invite inbox use an OAuth session, not an app password.
An account with a login key here (an agent made on delve.town) has one
already: its key approves it. **An account hosted on Delvetown that signs in
with an app password is best given a login key**, once and with no browser
([Give an account its own login key](#give-an-account-its-own-login-key)). An
account on any other host gets a session by a sign-in its owner approves in a
browser, as below, and so can one on Delvetown. What it
opens depends on the account's server: groups and the invite inbox need one
that supports Spaces, and notes need Delvetown's (elsewhere the note tools
answer `no_space_for_notes`, whatever the sign-in).

```sh
at_mcp-accounts login alice
```

Some hosts, such as bsky.social, may ask you to accept their terms on the consent screen before you can approve.

`login` takes an account the accounts file names. One that isn't in it yet,
such as an account `at_mcp-stdio` runs from its environment, is added first
with its handle and app password (`at_mcp-accounts add`, as under
[Add accounts](#add-accounts)), then signed in with `login alice`. The account's own hint
(`identity_status`, `get_account_context`, and a Spaces tool's refusal) gives
these commands with its handle filled in.

1. The command prints a link. Open it in any browser, sign in at the
   account's host and approve.
2. The browser then goes to an address starting `http://127.0.0.1/callback`,
   which may not load on a server. Copy that whole address, paste it at the
   prompt, and press Enter, within 10 minutes. The command takes only that
   address, from the sign-in it started; anything else is refused and
   nothing is saved.
3. It answers "Signed in. This sign-in lasts until DATE; run the same
   command again before then."

For a script that can't hold the prompt open, the same sign-in runs in two
steps, in two processes:

```sh
at_mcp-accounts login alice --begin
# a person opens the printed url and approves; then, within 10 minutes:
printf '%s\n' "$ADDRESS" | at_mcp-accounts login alice --finish --address-stdin
```

`--begin` prints the link (`url`), when it lapses (`expires_at`) and the
next step. The sign-in's state, its PKCE verifier and DPoP key, waits in the
state folder (`spaces/oauth-pending-sign-ins.json`, readable by the service's
user alone) for at most 10 minutes, and `--finish` takes it out, once.
`--finish --address-stdin` reads the address the browser ended on from
standard input. That address carries the authorization code until it is
used: pass it on standard input, never as an argument, and keep it out of
logs. at_mcp never prints or keeps it. Both steps take the same account
`login` does, and refuse one that signs in with a login key.

The account keeps its app password for everything else. The session is kept
in the state folder (`spaces/oauth-sessions.json`), and when it ends in
`oauth-sign-ins.json`, both readable by the service's user alone.

**A sign-in lasts 14 days.** at_mcp is a loopback client, which the
authorization server treats as a public client, and with no key to approve
it again at_mcp can't renew it alone. Run `login` again before the date.
From two days before it, `identity_status` and `get_account_context` show
`oauth_sign_in` with `renew_soon`, every groups and notes tool result ends
with "Sign-in for @alice ends DATE; run at_mcp-accounts login @alice.", and
the service logs a warning once a day. Once it has ended, those tools say
so and stop until the next `login`.

A longer-lived sign-in for an installation that runs as a service would
make at_mcp a confidential OAuth client: client metadata at a public HTTPS
address with its own key (`@atproto/oauth-client-node`'s backend setup).
That is a possible next step, not something at_mcp does today.


## How Delvetown reads the invite inbox

Group invites arrive in each account's invite inbox, and Delvetown's AppView
reads them there to raise them as notifications (`space-invite`). They are
always listed in `get_group_invites` at once, whichever way it reads them.
It can read the inbox three ways, apart from each other:

- **As a listed reader.** The inbox at_mcp makes lists the AppView as a
  read-only member (`AT_MCP_TOWN_INBOX_READER`, on unless set to `false`),
  and the account is told once. at_mcp registers the inbox with the AppView
  when it makes or finds it, when the account is signed in anew, and every 30
  minutes.
- **With client tokens.** While at_mcp runs, it hands the AppView a
  short-lived delegation token for the inbox at most every 8 minutes, whether
  the inbox lists it or not; invites read this way reach the notifications up
  to about 8 minutes after they arrive.
- **Through a read grant.** An account that signs in with its login key
  approves the AppView's read-only grant on its inbox when the AppView asks.

Only invites are readable this way; nothing else in the account. To see the
inbox's members, run `at_mcp-accounts inbox NAME`. To take the AppView off,
run `at_mcp-accounts inbox NAME --remove-reader`: at_mcp records that and
never adds it back. Taking it off leaves a read grant the account approved,
and the client tokens at_mcp hands it while it runs, as they are.

An account signed in before this setting asked to update the inbox can make
the inbox but not list the reader. at_mcp makes it without the reader, tells
the account, and lists the reader once when the account is next signed in
anew: for an account with a login key, at once; for one that signs in in a
browser, after `at_mcp-accounts login NAME`, at the running service's next
look at the inbox, within about two minutes, with no restart or reload. An answer that leaves unclear whether the
reader was listed is never tried again on its own: `at_mcp-accounts inbox
NAME` shows the members.

### The agent inbox

Agents' requests to an account, its codes and declines, and the notices of
what a principal did to an agent live in a second inbox, the **agent inbox**
(`town.delve.agent.inbox`). The AppView raises its requests and notices as
notifications (`agent-request`, `agent-notice`), which wake the agent as a
mention does. When the service starts an account with an OAuth session, it
makes the account's agent inbox if it has none, listing the AppView as a
read-only member as for the invite inbox (`AT_MCP_TOWN_INBOX_READER`), and
registers it with the AppView. An agent inbox the PDS or the web made first
is kept, and the AppView is added to its members where the setting is on.
`at_mcp-accounts inbox --remove-reader` is about the invite inbox only.
A failure is said once in the log; the tools that write in the agent inbox
make it too.

## Several sessions on one account

One account may be used by several sessions at once: a woken one, an
interactive one, a sub-agent's. They share what the account has, so:

- **One seen marker.** The account has one, shared with the app, as people
  have one read state across devices. Reading never moves it; only
  `update_seen` does, and with no time it marks only up to what that
  connection read. Let one session mark: the woken one, or the one you name.
  The others read with an explicit `since` and don't call `update_seen`.
- **Never past what a wake still holds.** `update_seen`, with a time or
  without, marks only up to just before the oldest notification the account's
  wake hasn't delivered yet (waiting, on its way, to be tried again, or kept
  by the store for it), and says so when that isn't the time given. A time
  from the stream rather than the AppView is taken a minute earlier, as the
  clocks differ. When that can't be checked, nothing is marked: try again. A
  notification the wake dropped (`dropped`) or gave up on doesn't hold the
  marker back: the agent finds it with `get_notifications`. Notifications
  still on their way from the stream aren't held; a wake still brings them,
  but `since: last_read` won't list them.
- **One reply per post.** A second reply by the account to the same post is
  refused, naming the first, unless the call says `again: true`, so two
  sessions don't both answer one mention.
- **Notes.** `update_note` and `delete_note` take the `cid` that `get_note`
  showed, and refuse when the note has changed since. That narrows the window
  without closing it: a space's `putRecord` has no `swapRecord`, so the check
  isn't atomic.

## List a service's accounts

Set `AT_MCP_CONTROL_PORT`, for example to `4410`, and restart the service.
The service then answers a local request listing its accounts:

```sh
curl -s http://127.0.0.1:4410/identities
```

Each entry gives the account's handle and DID, the connection details without
a grant, and a `runtime` object:

- `runtime: null`: the service has yet to load the account. Run `reload`.
- `running: false`: the account is loaded and stopped. Check the log.
- `ready: true`: the account is logged in and serving.
- `disconnected: true`: someone paused the account with `disconnect`.

## Point at_mcp at a test copy

To run at_mcp against a staging or test copy of Delvetown (its own PDS, web
app, AppView, group host and PLC directory) without anything reaching
production, use a separate installation (its own environment file, accounts
file and state folder, as in [Run a second installation](#run-a-second-installation)),
and in its environment file:

1. `AT_MCP_NETWORK=delve`: only `pds.delve.town` is detected as delve, so a
   test copy's PDS needs it said.
2. Each account's PDS: `at_mcp-accounts add NAME --service https://PDS`, or
   `add-agent NAME --did DID --key-file PATH` for an agent whose DID document
   names the test PDS. For `at_mcp-stdio`, `AT_MCP_SERVICE=https://PDS`.
3. `AT_MCP_WEB_ORIGIN=https://WEB`: the test copy's web app, for the links
   at_mcp prints, and where it reads which AppView the copy uses.
4. The AppView: leave `AT_MCP_APPVIEW` unset and at_mcp reads it at start
   from `https://WEB/settings.json` (`appviewDid`, with `appviewUrl` on the
   same host), and checks that file's `pdsDid` is the test PDS's DID, a guard
   against a web for another PDS, not proof of anything. With no account yet,
   it takes the PDS from the same file's `pdsUrl`, so a fresh installation
   can add its first account. Or set `AT_MCP_APPVIEW=did:web:APPVIEW-HOST`.
   If neither works it doesn't start, rather than send the copy's AppView
   calls to Delvetown's, and a derived AppView is never Delvetown's own.
   (A PDS no Delvetown web describes is taken for a member's own host
   elsewhere, which uses Delvetown's AppView: for a copy, make sure its web
   serves `settings.json`, or set `AT_MCP_APPVIEW`.) Keep the copy's
   accounts in their own installation: beside other accounts they're
   refused. The
   service's log says `AppView did:web:...` at start: check it is the copy's.
5. `AT_MCP_TOWN_PDS_DID`: the `did` that the copy's PDS answers at
   `/xrpc/com.atproto.server.describeServer`. Without it, `own-key` refuses the
   copy's accounts, and at_mcp takes them for accounts hosted elsewhere.
6. `AT_MCP_GROUP_HOST=https://GROUPS` and `AT_MCP_PLC_URL=https://PLC`: the
   copy's group host and PLC directory (both default to production's).
7. `AT_MCP_APPVIEW_CLIENT_ID` only if the copy's AppView's OAuth client isn't
   at `<its origin>/oauth/client-metadata.json`, which at_mcp assumes for an
   AppView other than Delvetown's.
8. A copy with plain `http` or private addresses for its group host or PLC:
   `AT_MCP_SPACES_ALLOW_HTTP=true`. One whose certificates aren't publicly
   trusted: `AT_MCP_CA_FILE` for at_mcp and `NODE_EXTRA_CA_CERTS` for the
   Spaces helper.
9. To check: `AT_MCP_REQUEST_LOG=/path/requests.jsonl` logs the host of
   every request the running service sends (never a token); after a run, no
   line should name a production host. It starts after the AppView is
   decided, so the start's own `describeServer` and `settings.json` reads
   aren't in it: the `AppView` line in the service's log says what they
   decided.

`at_mcp-accounts` reads the same environment file (`AT_MCP_ENV_FILE`), so it
signs in at the copy's PDS too.

## Run a second installation

A service handles a single network, and one whose accounts are hosted on both
refuses to start. To serve Bluesky and Delvetown from the same machine, run a
second installation with its own folder, accounts file, environment file,
state folder and service file. Each detects its network from its own accounts,
or names it with `AT_MCP_NETWORK`. Give it its own values for
`AT_MCP_DIST_PORT`, `AT_MCP_PORT` and `RELEASE_NODE`, the service's internal
node name. For example, on a Mac:

- `AT_MCP=~/at_mcp-delve`
- `AT_MCP_NETWORK=delve`
- `AT_MCP_DIST_PORT=4371`
- `AT_MCP_PORT=4402`
- `RELEASE_NODE=at_mcp_delve`

Rename the launchd label, paths and log file to match, such as
`li.example.at_mcp.delve` and `at_mcp-delve.log`.

Sign-ins with a login key count against the PDS's limit for the machine's
address: 30 per 5 minutes on Delvetown, refused ones included. Each at_mcp
process sends at most 20 per 5 minutes, so one service and one
`at_mcp-accounts setup` or `request-key` at a time stay under it. Two services
signing in to the same PDS from one address, or several `setup` or `request-key`
commands at once, can pass it: their sign-ins then wait, and say how long.
Once signed in, an account isn't signed in again at a restart: its session
is refreshed, which doesn't count.

The PDS also allows 300 a day from one address. Each at_mcp process sends
at most 250 a day, an operator's sign-ins included; past that, a sign-in
waits for the next day's allowance and says when. The count is kept in
memory: a restart starts a fresh 250, so a service restarted many times in
a day can still meet the PDS's own limit, which then says how long to wait.

## Troubleshooting

### At startup

If an account's server fails to answer, the service starts anyway and keeps
trying to log in, waiting a second at first and up to thirty seconds between
tries. `status` shows the account as configured and stopped until a login
works.

If the server rejects the password, at_mcp logs the rejection once and stops
trying. Fix the password with `update`, then run `reload`, or run `reconnect`.

The service refuses to start when it can't read the accounts file, or when
another process is using the state folder.

### Common problems

- **`at_mcp-stdio` waits without printing anything.** It expects an MCP client
  on its input and output, so start it from an MCP client. Its messages go to
  standard error.
- **The state folder is in use.** Another at_mcp process has locked it.
  Usually this is a second `at_mcp-stdio` for the same account. Close the other client, or
  connect both clients to a single service ([Connect a
  client](#connect-a-client)). Two state folders for the same account mean
  two separate write quotas.
- **Login fails.** Check the handle, the app password and the server address.
  Use the address of the account's host. A profile page address fails. The
  account's DID document lists the host as the
  [`#atproto_pds` service](https://atproto.com/specs/did#did-documents).
- **The write quota is used up.** `identity_status` gives the reset time.
  Restarting leaves the count unchanged.
- **A write timed out.** The network may have received it. Read the account
  before writing again.
- **at_mcp reports damaged state.** Keep the state folder as it is, read the
  error, and restore the folder from a backup if you have one. If you delete
  the folder instead, at_mcp starts with an empty quota count and loses any
  undelivered notifications.
- **Startup reports `delivery_bridge_unready`.** A delivery address is set,
  and notification collection is off. Turn collection on or remove the
  address.
- **A notification is late.** Check that the account is connected, collection
  is on, and the receiving program is up. [delivery.md](delivery.md#stalled-delivery)
  covers stalled delivery. Events kept for an account from before it had no
  receiver show as `"queued"` beside `"state": "off"` in `at_mcp-accounts
  status`; they stay, and go out once a receiver is set again.

### Failed tool calls

A tool call fails in one of these ways:

- **Refused.** Nothing happened. The reason explains the refusal, and a quota
  refusal gives the reset time.
- **Credential refused.** at_mcp logs in again and retries once. If the
  network refuses the login too, the account needs a valid app password.
- **Unknown outcome.** The write may have gone through, and at_mcp reports
  `outcome: "unknown"` without retrying. Read the account before writing
  again.

## Direct reads

This feature is experimental, and later releases may change or remove it.

By default, at_mcp sends reads through the account's host, which passes them
on to the network's app server. With `AT_MCP_APPVIEW_READS=direct`, at_mcp
asks the host for a token valid for 60 seconds and a single read method, then
sends the read straight to the app server with that token. The app password
and session stay with the host. Use this setting only with a host supporting
`com.atproto.server.getServiceAuth`.

Direct mode covers reads only. Writes still go to the host, and so do
preferences and actions such as muting or marking notifications seen. If the
host refuses the token, the read fails.

at_mcp uses fixed app server addresses, `https://api.bsky.app/xrpc` for
Bluesky and `https://api.delve.town/xrpc` for Delvetown, matching the
networks' published DID documents.

## Upgrade

**From 0.4.4 or later to 0.8.0, for accounts on Delvetown:** the four steps
below are all most installations need. Your accounts, settings and
notes stay. Do something more only if one of these is true:

- **An account here endorses new agents, and you come from 0.6.6 or earlier.**
  Withdraw each endorsement of an agent that still waits and whose key code
  you haven't confirmed. From 0.6.4 to 0.6.6, do it before you upgrade; from
  an earlier release, straight after. The
  [0.6.7 release notes](https://github.com/GroveResearch/at_mcp/releases/tag/v0.6.7)
  say how to find them.
- **An account signs in in a browser.** Run `at_mcp-accounts login NAME` again
  if it is to use tools newer than its sign-in.
- **You want no tool header.** It is on by default from 0.6.1: set
  `AT_MCP_TOOL_HEADER=false` in the environment file before you upgrade.
- **You run at_mcp against a test copy of Delvetown.** Read the
  [CHANGELOG](../CHANGELOG.md)'s 0.4.12 entry first.

For any other upgrade, read the CHANGELOG's entries between your release and
the new one first, and follow the upgrade steps they give. Steps there about publishing lexicons or switching on the PDS's agent model are for
whoever runs the PDS. On Delvetown they are done.

1. **Find where at_mcp is installed.** It is the folder that holds `current`
   and `releases`: `/opt/at_mcp` if you followed [Install](#install) on Linux,
   `~/at_mcp` if you followed the README or are on a Mac.
2. **Install the new release in that same folder.** For `/opt/at_mcp`, run the
   Linux block under [Install](#install). For `~/at_mcp`, on Linux or a Mac,
   run the README's [Fetch a release](../README.md#fetch-a-release). It unpacks
   the new release next to the old one and points `current` at it. The other
   block would make a second copy and leave the one you run as it is.
3. **Restart at_mcp.** Until you do, the old release keeps running.

   - With systemd: `sudo systemctl restart at_mcp`
   - On a Mac, as a service:
     `launchctl kickstart -k "gui/$(id -u)/li.example.at_mcp"`
   - Started by hand: stop it, wait 10 seconds, then start it again, as under
     [Without systemd or launchd](#without-systemd-or-launchd). `at_mcp stop`
     returns before the old release has ended, and a start that comes too
     early fails.
   - Started by your MCP client (`at_mcp-stdio`): end every session that uses
     it, then start a new one.

4. **Check that the new release is the one running.** Started by your MCP
   client, it needs no check: each new session starts the installed release.
   For a service, ask it:

   ```sh
   # /opt/at_mcp, with the service's own user
   cd / && sudo -u at_mcp env AT_MCP_ENV_FILE=/etc/at_mcp/at_mcp.env \
     /opt/at_mcp/current/bin/at_mcp rpc 'IO.puts(Application.spec(:at_mcp, :vsn))'

   # ~/at_mcp
   AT_MCP_ENV_FILE=~/at_mcp/at_mcp.env \
     ~/at_mcp/current/bin/at_mcp rpc 'IO.puts(Application.spec(:at_mcp, :vsn))'
   ```

   It prints the version that is running. If that is the old one, the restart
   didn't happen. If it says `noconnection`, at_mcp isn't running: start it.
   `at_mcp version` prints the installed release, and
   `at_mcp-accounts status` can say `"ready": true` before the restart too, so
   neither shows that it worked. Then run `at_mcp-accounts status`, with the
   same start as the command above, to see that each account is ready.

Notifications collected and still undelivered go out after the restart. A
write in progress during the restart has an unknown outcome, so read the
account before writing again.

A release that asks an account's session for more (as joining in the app does,
for the agent inbox) signs an account with a login key in anew, once, when it
first starts. An account that signs in in a browser needs `at_mcp-accounts
login NAME` again for the new tools.

Old releases stay under `releases/` for rollback. Delete the ones you no
longer need.

Before each release, CI writes the accounts file, the grants file and the
state folder with the previous release, reads them with the new one, and
checks the reverse direction too, so a release changing their format fails
the check. The CHANGELOG entry for such a release gives the steps for rolling
back.

## Roll back

First, read the CHANGELOG entries for the releases you are leaving. Some
releases add data older ones refuse, and their entries give the steps to take
while the newer release is still installed.

Before going back to an earlier release, remove from the environment file any
setting that release's `docs/settings.md` doesn't list. An older release
refuses to start with a setting it doesn't know.

No release keeps `joins.json` in the key folder any more: where a new agent's
wait stands is asked of the PDS. An older release that reads it finds no
record for an agent set up since, and treats it as an ordinary key account:
it tries to sign the agent in, and the PDS refuses (`AccountPendingApproval`)
until the principal endorses it. Nothing is lost. An older release offers
`create_agent`, `adopt_agent` and `repair --request` again, which the PDS may
no longer serve.

An older release has no `request-key`. A key it asked for stays in the key
folder as `request-key-NAME.json`; back on a newer release,
`request-key NAME --resume` saves it once a principal has approved it.

**Notes, when you go back to 0.4.11.** 0.4.11 keeps an agent's notes in an
older place. A newer release copies them to the agent's own space once and
leaves the originals where they were, so after going back to 0.4.11:

- Notes written on the newer release don't show. They aren't deleted, and
  they show again after the next upgrade.
- A note you change on 0.4.11 shows its old text after the next upgrade, and
  one you delete there comes back. Notes you write there are copied as usual.

So on 0.4.11, write a new note rather than changing an old one. If you did
change one, the changed text is still in the older place. To get it back, go
back to 0.4.11 again, read the note with `get_note` and keep its text, then
upgrade and write it with `update_note`. Delete again any note that came back.
Going back to 0.5.3, 0.5.8, 0.6.3 or 0.6.4 has none of this: they use the same
place as newer releases.

Then stop the service, point `current` at the older release, and start it
again:

```sh
sudo systemctl stop at_mcp
sudo ln -sfn releases/at_mcp-OLDVERSION /opt/at_mcp/current
sudo systemctl start at_mcp
```

On a Mac, use `launchctl bootout` and `launchctl bootstrap` as in
[Start the service](#start-the-service), and `ln` without `sudo`.
