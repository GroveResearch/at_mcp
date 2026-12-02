// The guard on every Spaces request: these go to the hosts DID documents
// name (a group's host, from the group's DID document; a member's PDS), and
// any group can name any address there. As at_mcp's own requests to group
// hosts (lib/at_mcp/spaces/guard.ex), and as the shared group-resolution
// contract says (delvetown-web#596, group-resolution.md §6):
//
// - https only, to public addresses only: each name is resolved when the
//   connection is made, and a private, loopback, link-local or other
//   special-purpose address is refused (@atproto-labs/fetch-node's unicast
//   lookup, so DNS can't answer one address to the check and another to
//   the connection);
// - no redirects followed: a redirect comes back as the answer it is, which
//   lex-space refuses;
// - 10 s for the whole answer, and at most 8 MiB of it (a page of records).
//
// `allowPrivate` (AT_MCP_SPACES_ALLOW_HTTP: a local test network or a
// staging lane) also allows http and private addresses; the rest holds.
// `trusted` origins are the operator's own (its group host, its PLC
// directory), not ones a DID document named: the address checks are
// skipped for them, and no redirect is followed there either.
import { safeFetchWrap } from '@atproto-labs/fetch-node'

export const SPACES_MAX_ANSWER = 8 * 1024 * 1024
export const SPACES_TIMEOUT_MS = 10_000

export function guardedFetch(
  fetch: typeof globalThis.fetch,
  {
    allowPrivate = false,
    trusted = [],
    maxAnswer = SPACES_MAX_ANSWER,
    timeout = SPACES_TIMEOUT_MS,
  }: { allowPrivate?: boolean; trusted?: string[]; maxAnswer?: number; timeout?: number } = {},
): typeof globalThis.fetch {
  const safe = safeFetchWrap({
    fetch: fetch as never,
    ssrfProtection: true,
    allowHttp: allowPrivate,
    allowPrivateIps: allowPrivate,
    allowCustomPort: true,
    allowIpHost: true,
    responseMaxSize: maxAnswer,
    timeout,
    // The redirect mode is always given here: manual, so none is followed.
    allowImplicitRedirect: true,
  })
  const own = new Set(trusted.map((o) => new URL(o).origin))
  return ((input: RequestInfo | URL, init?: RequestInit) => {
    const url = input instanceof Request ? input.url : String(input)
    const sent = { ...(init ?? {}), redirect: 'manual' as const }
    if (own.has(new URL(url).origin)) {
      return fetch(input as never, { ...sent, signal: init?.signal ?? AbortSignal.timeout(timeout) } as never)
    }
    return safe(input as never, sent as never)
  }) as typeof globalThis.fetch
}
