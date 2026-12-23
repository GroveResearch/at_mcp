"""A AtMcp installation pointed at a test copy of Delvetown, and accounts on it.

For the checks that need the real servers' answers (scripts/upgrade_matrix.py,
scripts/lifecycle_check.py, scripts/outside_account.py). The copy is running already; a JSON file says
where it is (`Copy`). Nothing here can reach production: `Copy` refuses
addresses that aren't on this machine, and `refuse_production` refuses to run
where production's names resolve. Every request each installation sent is read
back from AT_MCP_REQUEST_LOG (`Town.foreign_hosts`).

The JSON file:

  pds, pdsDid        the account server's address and DID
  plc                its PLC directory
  appview.did        the AppView's DID
  groupHost.url      the group host
  townSignup.admin   where Town invites are issued (POST /issue-invites)
  control            optional: POST /restart/pds?agentManagedSpace=true|false
                     restarts the account server with agents' own spaces on or
                     off (PDS_AGENT_MANAGED_SPACE), on the same data
  refPds             only for scripts/outside_account.py: `url` and
                     `handleDomain` of a second account server, Bluesky's
                     reference PDS, on the same PLC directory, whose accounts
                     the AppView also follows
"""

import http.client
import json
import pathlib
import re
import socket
import subprocess
import threading
import urllib.error
import urllib.parse
import urllib.request

from release_run import Foreground, Install, poll

PRODUCTION = ("delve.town", "pds.delve.town", "api.delve.town", "groups.delve.town",
              "plc.directory", "bsky.social")
LOOPBACK = ("localhost", "127.0.0.1", "::1")


def refuse_production():
    """Stops unless production's names don't resolve on this machine."""
    for host in PRODUCTION:
        try:
            socket.getaddrinfo(host, 443)
        except OSError:
            continue
        raise SystemExit("refusing to run: %s resolves here, so production is reachable. Block it first." % host)


class Refused(Exception):
    """An XRPC call or a tool call that was refused; `body` is the answer."""

    def __init__(self, what, status, body):
        super().__init__("%s: %s %s" % (what, status, json.dumps(body)[:600]))
        self.status, self.body = status, body


def http_json(url, body=None, token=None, method=None, headers=None):
    headers = {"Accept": "application/json", **(headers or {})}
    data = None
    if body is not None:
        data, headers["Content-Type"] = json.dumps(body).encode(), "application/json"
    if token:
        headers["Authorization"] = "Bearer " + token
    request = urllib.request.Request(url, data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(request, timeout=60) as response:
            return json.loads(response.read() or b"{}")
    except urllib.error.HTTPError as error:
        raw = error.read()
        try:
            answer = json.loads(raw)
        except ValueError:
            answer = {"text": raw.decode(errors="replace")[:400]}
        raise Refused(url.split("/xrpc/")[-1].split("?")[0], error.code, answer) from None


class Copy:
    """The running test copy."""

    def __init__(self, path):
        info = json.loads(pathlib.Path(path).read_text())
        self.pds, self.pds_did, self.plc = info["pds"], info["pdsDid"], info["plc"]
        self.appview_did = info["appview"]["did"]
        self.appview_url = info["appview"].get("url")
        self.group_host = info["groupHost"]["url"]
        self.invites = info["townSignup"]["admin"]
        self.control = info.get("control")
        outside = info.get("refPds") or {}
        self.outside, self.outside_domain = outside.get("url"), outside.get("handleDomain", ".test")
        for url in (self.pds, self.plc, self.group_host, self.invites, self.control, self.appview_url, self.outside):
            if url and urllib.parse.urlsplit(url).hostname not in LOOPBACK:
                raise SystemExit("refusing to run: %s is not on this machine" % url)
        refuse_production()

    def xrpc(self, nsid, body=None, token=None, **params):
        query = "?" + urllib.parse.urlencode(params) if params else ""
        return http_json("%s/xrpc/%s%s" % (self.pds, nsid, query), body, token)

    def invite(self, account="admin", count=1):
        """`count` unused Town invites belonging to `account`; the first one's code."""
        got = http_json(self.invites + "/issue-invites", {"accounts": [account], "count": count, "useCount": 1})
        return got["codes"][0]["codes"][0]

    def person(self, name, password=None):
        """An account made with a password, as a person signs up."""
        handle, password = name + ".test", password or name + "-account-password"
        made = self.xrpc("com.atproto.server.createAccount",
                         {"handle": handle, "email": name + "@example.com", "password": password,
                          "inviteCode": self.invite()})
        return {"name": name, "handle": handle, "did": made["did"], "password": password,
                "token": made["accessJwt"]}

    def outsider(self, name):
        """A person whose account is on the outside server, and a member of
        Delvetown: it joins with an invite, through its own server."""
        assert self.outside, "the copy has no outside account server (refPds)"
        handle, password = name + self.outside_domain, name + "-account-password"
        made = http_json(self.outside + "/xrpc/com.atproto.server.createAccount",
                         {"handle": handle, "email": name + "@example.com", "password": password})
        http_json(self.outside + "/xrpc/town.delve.membership.join", {"inviteCode": self.invite()},
                  made["accessJwt"], headers={"atproto-proxy": self.appview_did + "#bsky_appview"})
        return {"name": name, "handle": handle, "did": made["did"], "password": password,
                "token": made["accessJwt"], "service": self.outside}

    def app_password(self, person):
        made = http_json(person.get("service", self.pds) + "/xrpc/com.atproto.server.createAppPassword",
                         {"name": "at_mcp"}, person["token"])
        return made["password"]

    def record(self, uri, service=None, token=None):
        """The record at `uri` as `service` has it now, or None. An account's
        own server holds it; another asks its default AppView."""
        repo, collection, rkey = uri[len("at://"):].split("/")
        query = urllib.parse.urlencode({"repo": repo, "collection": collection, "rkey": rkey})
        try:
            return http_json("%s/xrpc/com.atproto.repo.getRecord?%s" % (service or self.pds, query), token=token)["value"]
        except Refused as refused:
            if refused.body.get("error") == "RecordNotFound" and not token:
                return None
            raise

    def did(self, handle):
        return self.xrpc("com.atproto.identity.resolveHandle", handle=handle)["did"]

    def exists(self, did):
        """Whether the account server still hosts `did`."""
        try:
            return self.xrpc("com.atproto.sync.getRepoStatus", did=did).get("active", False)
        except Refused as refused:
            if refused.body.get("error") == "RepoNotFound":
                return False
            raise

    def posts(self, did):
        """The texts of `did`'s public posts, read from the server with no session."""
        return [r["value"]["text"] for r in
                self.xrpc("com.atproto.repo.listRecords", repo=did, collection="town.delve.feed.post", limit=100)["records"]]

    def own_spaces(self, on):
        """Restarts the account server with agents' own spaces on or off."""
        assert self.control, "the copy has no control address"
        http_json("%s/restart/pds?agentManagedSpace=%s" % (self.control, "true" if on else "false"), {}, method="POST")
        said = self.xrpc("com.atproto.server.describeServer")
        assert said.get("town.delve", {}).get("agentFeatures", {}).get("managedSpace") is on, said

    def approve_in_browser(self, url, person):
        """What a person does on the server's sign-in page: signs in and
        approves. Answers the address the browser is sent to."""
        parts = urllib.parse.urlsplit(url)
        cookies = {}

        def ask(method, path, headers, body=None):
            connection = http.client.HTTPConnection(parts.hostname, parts.port, timeout=60)
            connection.request(method, path, body, headers)
            response = connection.getresponse()
            text = response.read().decode()
            for line in response.headers.get_all("set-cookie") or []:
                name, _, value = line.split(";")[0].partition("=")
                cookies[name.strip()] = value.strip()
            connection.close()
            return response, text

        response, text = ask("GET", parts.path + "?" + parts.query, {
            "Sec-Fetch-Site": "cross-site", "Sec-Fetch-Mode": "navigate", "Sec-Fetch-Dest": "document",
            "Accept": "text/html"})
        assert response.status == 200, (response.status, response.headers.get("location"), text[:300])
        origin = "%s://%s" % (parts.scheme, parts.netloc)

        def api(name, body):
            response, text = ask("POST", "/@atproto/oauth-provider/~api/" + name, {
                "Content-Type": "application/json", "Sec-Fetch-Site": "same-origin",
                "Sec-Fetch-Mode": "same-origin", "Sec-Fetch-Dest": "empty", "Origin": origin, "Referer": url,
                "X-CSRF-Token": cookies["csrf-token"],
                "Cookie": "; ".join("%s=%s" % pair for pair in cookies.items())}, json.dumps(body))
            assert 200 <= response.status < 300, (name, response.status, text[:300])
            return json.loads(text)

        signed_in = api("sign-in", {"locale": "en", "identifier": person["handle"],
                                    "password": person["password"], "remember": True})
        back = urllib.parse.urlsplit(api("consent", {"did": signed_in["account"]["did"]})["url"])
        asked = dict(urllib.parse.parse_qsl(back.query))
        target = asked.pop("redirect_uri", "http://127.0.0.1/callback")
        keep = {k: asked[k] for k in ("code", "state", "iss", "error", "error_description") if k in asked}
        return target + ("&" if "?" in target else "?") + urllib.parse.urlencode(keep)


class Client:
    """An MCP client of a running service, holding one account's grant."""

    def __init__(self, port, authorization):
        self.port, self.authorization = port, authorization
        self.session, self.ids, self.lock = None, 0, threading.Lock()

    def request(self, method, params, notify=False):
        body = {"jsonrpc": "2.0", "method": method, "params": params}
        if not notify:
            self.ids += 1
            body["id"] = self.ids
        headers = {"Content-Type": "application/json", "Accept": "application/json, text/event-stream",
                   "Authorization": self.authorization}
        if self.session:
            headers["Mcp-Session-Id"] = self.session
        request = urllib.request.Request("http://127.0.0.1:%d/mcp" % self.port, json.dumps(body).encode(), headers)
        with urllib.request.urlopen(request, timeout=180) as response:
            self.session = response.headers.get("Mcp-Session-Id") or self.session
            text = response.read().decode()
        if notify:
            return None
        lines = [line[5:] for line in text.splitlines() if line.startswith("data:")] or [text]
        answer = next(m for m in map(json.loads, lines) if m.get("id") == body["id"])
        if "error" in answer:
            raise Refused(method, "rpc", answer["error"])
        return answer["result"]

    def request_in_session(self, method, params):
        if self.session is None:
            self.request("initialize", {"protocolVersion": "2025-06-18", "capabilities": {},
                                        "clientInfo": {"name": "at_mcp-town-check", "version": "0"}})
            self.request("notifications/initialized", {}, notify=True)
        return self.request(method, params)

    def call(self, tool, **arguments):
        """A tool's structured result; `Refused` when it answers an error."""
        with self.lock:
            try:
                result = self.request_in_session("tools/call", {"name": tool, "arguments": arguments})
            except urllib.error.HTTPError as error:
                # The session ended with the account's process (a stop, a
                # reload, a restart): a client starts another, as MCP says.
                if error.code != 404 or self.session is None:
                    raise
                self.session = None
                result = self.request_in_session("tools/call", {"name": tool, "arguments": arguments})
        text = "\n".join(c.get("text", "") for c in result.get("content", []))
        structured = result.get("structuredContent")
        if structured is None:
            try:
                structured = json.loads(text)
            except ValueError:
                structured = {"text": text}
        if result.get("isError"):
            raise Refused(tool, "refused", structured if structured else {"text": text})
        return structured


class Town(Install):
    """One installation on the copy, as docs/operations.md, "Point at_mcp at a
    test copy", says. `installs` run side by side, each with its own folder,
    ports and node name."""

    def __init__(self, root, copy, examples, name):
        super().__init__(Foreground(root, examples), copy)
        self.copy, self.name = copy, name
        self.request_log = pathlib.Path(root) / "requests.jsonl"
        # What the current release's docs/settings.md lists beyond the first
        # settings: a release refuses to start with one it doesn't know.
        self.extra, self.setup_only = {}, {}

    def settings(self):
        settings = super().settings()
        settings["RELEASE_NODE"] = "at_mcp_" + re.sub(r"\W", "_", self.name)
        settings.update({
            "AT_MCP_NETWORK": "delve",
            "AT_MCP_PLC_URL": self.copy.plc,
            "AT_MCP_GROUP_HOST": self.copy.group_host,
            "AT_MCP_SPACES_ALLOW_HTTP": "true",
            "AT_MCP_WEB_ORIGIN": "http://localhost:1",
            "AT_MCP_REQUEST_LOG": str(self.request_log),
            "AT_MCP_TOOLS": "full",
        })
        settings.update(self.extra)
        settings.update(self.setup_only)
        return settings

    def use(self, release, version):
        """Points `current` at `release` with the settings it knows. A release
        before 0.4.12 has no setting for the AppView: it is given the copy's
        on the Erlang command line, which only a test does."""
        self.repoint(release)
        appview = version < (0, 4, 12)
        self.extra = {} if appview else {"AT_MCP_APPVIEW": self.copy.appview_did,
                                         "AT_MCP_TOWN_PDS_DID": self.copy.pds_did}
        self.manager.env.pop("ELIXIR_ERL_OPTIONS", None)
        if appview:
            self.manager.env["ELIXIR_ERL_OPTIONS"] = (
                '-at_mcp appview [{service,<<"%s#bsky_appview">>},{url,<<"%s/xrpc">>}]'
                % (self.copy.appview_did, self.copy.appview_url))
        self.lay_out()

    def client(self, name, scope="manage"):
        """A client with a new grant for `name`."""
        printed = self.accounts(["connection", name, "--scope", scope, "--tools", "full", "--format", "json"])
        (entry,) = json.loads(pathlib.Path(printed["mcp_file"]).read_text())["mcpServers"].values()
        headers = entry["headers"]
        return Client(self.mcp_port, headers.get("authorization") or headers["Authorization"])

    def states(self):
        return {name: "disconnected" if row.get("disconnected") else "ready" if row.get("ready") else "down"
                for name, row in self.status().items()}

    def sign_in_for_spaces(self, name, person):
        """`login`, for an account with no login key, in its two steps."""
        begun = self.accounts(["login", name, "--begin"])
        address = self.copy.approve_in_browser(begun["url"], person)
        return self.accounts(["login", name, "--finish", "--address-stdin"], stdin=address + "\n")

    # --- accounts, as each release makes them ---

    def add_person(self, name, person, password=None):
        """`add`, with the account's own password or an app password."""
        return self.accounts(["add", name, "--handle", person["handle"],
                              "--service", person.get("service", self.copy.pds), "--password-stdin"], stdin=(password or person["password"]) + "\n")

    def reload(self):
        """`reload`, whether or not every account started."""
        p = self.accounts(["reload"], check=False)
        return json.loads(p.stdout or "{}")

    def helper(self, op, **params):
        """One operation of the running release's Spaces helper."""
        pairs = ", ".join('%s: "%s"' % pair for pair in params.items())
        return json.loads(self.rpc('{:ok, got} = AtMcp.Spaces.Helper.call("%s", %%{%s}); IO.puts(Jason.encode!(got))'
                                   % (op, pairs)))

    def own_key(self, name, person):
        """The account's own login key, from its password. Answers None, or
        why it had to be enrolled by hand: a release before 0.5.1 doesn't
        send the password with the key, which a current server asks for."""
        p = self.accounts(["own-key", name, "--password-stdin"], stdin=person["password"] + "\n", check=False)
        if p.returncode == 0:
            return None
        key = str(self.manager.state / "keys" / ("login-%s.json" % person["did"].replace(":", "_")))
        self.manager.make_private_dir(self.manager.state / "keys")
        made = self.helper("key.generate", keyFile=key)["didKey"]
        proof = self.helper("key.prove", keyFile=key, iss=person["did"], sub=person["did"],
                            aud=self.copy.pds_did, lxm="town.delve.agent.enrollKey")["proof"]
        self.copy.xrpc("town.delve.agent.enrollKey", {
            "did": person["did"], "loginKey": made, "loginKeyProof": proof, "password": person["password"]},
            person["token"])
        self.accounts(["key", name, "--key-file", key])
        self.accounts(["forget-password", name])
        return p.stderr.strip().splitlines()[-1]

    def join(self, name, handle, principal, principal_client, version):
        """A new agent of `principal`, joined the way `version` does it:
        made by its principal (`create_agent`) before 0.5, set up and let in
        with its key code since. Its DID."""
        self.copy.invite(principal["did"])
        if version < (0, 5):
            made = principal_client.call("create_agent", handle=handle, invite_code=self.copy.invite(principal["did"]))
            self.accounts(["add-agent", name, "--did", made["did"], "--service", self.copy.pds])
            self.reload()
            return made["did"]
        asked = self.accounts(["setup", name, "--principal", principal["handle"], "--handle", handle,
                               "--service", self.copy.pds, "--format", "json"])
        did = asked["account"]["did"]
        code = asked["fingerprint"]
        principal_client.call("endorse_agent" if version >= (0, 6) else "approve_request", agent=did, key_code=code)
        # A running service may have let it in already, at its next look.
        self.accounts(["setup", name, "--resume", "--format", "json"], check=False)
        self.reload()
        return did

    def old_notes(self, name, space):
        """{rkey: text} of the notes `name` wrote in `space`, read with its
        own session: the place a release before agents' own spaces kept them."""
        return json.loads(self.rpc(
            '{:ok, _, s} = GenServer.call(AtMcp.Identity.effects_name("%s"), :session, 30_000); '
            '{:ok, got} = AtMcp.Spaces.helper_for_agent_space(s, "space.records.list", '
            '%%{space: "%s", collection: "town.delve.notes.note", limit: 100}); '
            'IO.puts(Jason.encode!(Map.new(got["records"], &{List.last(String.split(&1["uri"] || &1["rkey"], "/")), '
            'get_in(&1, ["value", "text"])})))' % (name, space)))

    def hosts(self):
        """{host: requests} this installation sent, from its request log."""
        counts = {}
        if self.request_log.exists():
            for line in self.request_log.read_text().splitlines():
                host = json.loads(line).get("host") or "?"
                counts[host] = counts.get(host, 0) + 1
        return counts

    def foreign_hosts(self):
        """The hosts asked that aren't this machine's. A test account's own
        handle (`.test`, or the outside server's domain, which never resolve)
        is asked for its DID and isn't counted."""
        return sorted(h for h in self.hosts() if h.rsplit(":", 1)[0].strip("[]") not in LOOPBACK
                      and not h.endswith((".test", self.copy.outside_domain)))


__all__ = ["Client", "Copy", "Refused", "Town", "http_json", "poll", "subprocess"]
