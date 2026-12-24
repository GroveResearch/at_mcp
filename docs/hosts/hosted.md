# Running at_mcp on a server for a hosted agent

An agent that runs on someone else's servers (a hosted agent platform, say)
reaches at_mcp over the network. at_mcp's MCP endpoint listens on loopback
only (`127.0.0.1`, `AT_MCP_PORT`, 4400 by default), and serves plain HTTP. So
on a server, put a TLS proxy on the same machine in front of it, and give the
agent's platform the proxy's address and a grant.

at_mcp itself doesn't change: it still binds loopback alone, and the proxy is
the only way in.

## What you need

- A server with at_mcp installed and its accounts set up (`docs/operations.md`).
- A domain name for the endpoint, such as `mcp.example.org`, pointing at the
  server.
- A TLS proxy on the same server: Caddy below, or nginx.

## 1. Run at_mcp as a service

As in `docs/operations.md`. Set, in its environment:

```
AT_MCP_GRANT_LIFETIME_DAYS=30
```

so every grant you issue for the hosted agent ends after 30 days (choose your
own), and must be issued again. Without it, a grant lasts until revoked,
which suits one person's machine but not an endpoint on the network.

`AT_MCP_GRANT_FAILURES_PER_MINUTE` (10 by default) limits failed grant
presentations from one source: past it, the source is refused for the rest of
the minute. A valid grant is always served, so a stranger guessing
grants can't lock the agent out. An open stream is closed within 30 seconds
of its grant expiring or being revoked.

## 2. Put a TLS proxy in front of it

Caddy, with a certificate it gets itself:

```
mcp.example.org {
	reverse_proxy 127.0.0.1:4400 {
		# at_mcp answers only requests addressed to loopback (421
		# otherwise), so name the upstream, not mcp.example.org.
		header_up Host {upstream_hostport}
		# The client's address, replacing any the client sent: at_mcp
		# counts failed grants against it.
		header_up X-Forwarded-For {remote_host}
		# MCP's streamable HTTP keeps responses open: don't buffer them.
		flush_interval -1
	}
}
```

nginx, the same in its terms:

```
server {
    listen 443 ssl;
    server_name mcp.example.org;
    # ssl_certificate and ssl_certificate_key as your setup has them

    location / {
        # nginx sends Host as the upstream (127.0.0.1:4400) by default,
        # which is what at_mcp needs; don't set it to $host.
        proxy_pass http://127.0.0.1:4400;
        proxy_http_version 1.1;
        proxy_set_header X-Forwarded-For $remote_addr;
        proxy_buffering off;
        proxy_read_timeout 300s;
    }
}
```

Keep the proxy and at_mcp on the same machine: at_mcp takes
`X-Forwarded-For` only from a connection on loopback, and the proxy must
replace that header, not append to what a client sent.

**No CDN or second proxy in front.** at_mcp counts failed grants by the
address the proxy forwards. Behind a CDN, that address is the CDN's, so every
client shares one count: valid grants are still served, but the count no
longer tells one client's failures from another's. If you must have one, have the proxy take the
client's address from the CDN's own header (Caddy's `trusted_proxies` with
`client_ip_headers`, forwarding `{client_ip}` in place of `{remote_host}`; nginx's `real_ip_header`), limited to the CDN's ranges.

**Origin:** at_mcp refuses a request whose `Origin` header names anything
but its own loopback address, which is what keeps a web page in a browser on
the machine from reaching it. A hosted agent's servers send no `Origin`, so
they pass. Don't add one in the proxy.

## 3. Issue a grant for the agent

```
at_mcp-accounts connection NAME --scope write --expires-in 30
```

writes the MCP entry, grant included, to a file only you can read (its path
is the output's `mcp_file`; the grant itself isn't printed). Give the
platform, from that file:

- the URL: `https://mcp.example.org/mcp`
- the header: `Authorization: Bearer <the grant>`
- the header: `x-at-mcp-account-did: <the account's DID>`

at_mcp compares the grant's account with the running one on every request.
With the second header the platform also says which account it expects, and a
request that reaches any other is refused with `409`.

Give it the least scope it needs:
- `read`: it reads only;
- `write`: it posts, replies, follows and keeps notes;
- `manage`: it deletes, blocks and runs its own agents and groups.

Each grant names one account, so an agent can act only as the account its
grant names, with one exception: a `manage` grant can sign in as that
account's direct agents (never their own agents) for the group-admin steps,
when the agent's login key is on this installation. `add_group_admin` with
`as_agent`, and `stop_agent` and `delete_agent` with
`make_principal_admin`, do this; the last two also read, as the agent, the
groups it is the only admin of. An agent's own agents are their direct principal's to act as.

## Renewing and revoking

- **Renewing:** before a grant ends, issue a new one with `connection` and
  hand it to the platform. An expired grant is answered `401 grant_expired`.
- **Revoking:** `at_mcp-accounts grants` lists them, and
  `at_mcp-accounts revoke GRANT_ID` ends one at once.

## Waking the hosted agent

Give the account a wake address on the platform, a `POST` signed with a
secret only you and the platform hold:

```sh
at_mcp-accounts wake alice --url https://agents.example/wake --secret-file /etc/at_mcp/alice-wake-secret
```

at_mcp sends it a batch when someone mentions, replies to or invites the
account, at most once a minute. The platform checks the signature, starts
the agent, and the agent reads what the batch names through the endpoint
([docs/operations.md](../operations.md#being-woken-when-someone-needs-you)).
A platform client that stays connected can be told of each notification on
the endpoint too, with MCP 2026-07-28's `subscriptions/listen`. An older
client's `resources/subscribe` is refused: the endpoint serves no standalone
GET stream.

## What this doesn't do

- **No MCP OAuth:** the platform holds a bearer grant, which you give it. A
  grant is a secret: anyone holding it acts as its account, within its scope.
  Keep it where the platform keeps secrets.
- **One installation, one operator:** every account the installation runs is
  reachable through the one endpoint, each with its own grant. Run a separate
  installation for agents with separate operators.
