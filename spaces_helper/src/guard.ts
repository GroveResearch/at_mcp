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
import { lookup as dnsLookup, type LookupAddress } from 'node:dns'
import { isIPv6 } from 'node:net'
import { safeFetchWrap } from '@atproto-labs/fetch-node'
import ipaddr from 'ipaddr.js'

/**
 * An IPv4 address carried in IPv6 as itself: IPv4-mapped (`::ffff:a.b.c.d`,
 * as some resolvers answer AAAA for a name with only an A record) and the
 * deprecated IPv4-compatible form (`::a.b.c.d`) become `a.b.c.d`, so the
 * unicast check judges the IPv4 address and the connection goes to it over
 * IPv4. Every other IPv6 address is left as it is: NAT64's `64:ff9b::/96`
 * and SIIT's `::ffff:0:a.b.c.d` reach IPv4 through a translator whose
 * network the helper can't see, and the unicast check refuses them.
 */
export function unmapAddress(address: string): { address: string; family: 4 | 6 } {
  if (!isIPv6(address)) return { address, family: 4 }
  const ip = ipaddr.IPv6.parse(address)
  if (ip.isIPv4MappedAddress()) return { address: ip.toIPv4Address().toString(), family: 4 }
  const p = ip.parts
  if (p.slice(0, 6).every((x) => x === 0) && (p[6] > 0 || p[7] > 1)) {
    return { address: `${p[6] >> 8}.${p[6] & 255}.${p[7] >> 8}.${p[7] & 255}`, family: 4 }
  }
  return { address, family: 6 }
}

// dns.lookup with each answer unmapped (`unmapAddress`), for the guard's
// connect-time check: the check and the connection see the same address.
export const unmappedLookupWith = (base: typeof dnsLookup) =>
  ((hostname: string, options: { all?: boolean } & Record<string, unknown>, callback: (...a: unknown[]) => void) => {
  base(hostname, { ...options, all: true }, (err: NodeJS.ErrnoException | null, addresses: LookupAddress[]) => {
    if (err) return callback(err, options?.all ? [] : undefined, undefined)
    const seen = new Set<string>()
    const out: LookupAddress[] = []
    for (const a of addresses as LookupAddress[]) {
      const u = unmapAddress(a.address)
      if (seen.has(u.address)) continue
      seen.add(u.address)
      out.push(u)
    }
    // IPv4 first, as at_mcp connects.
    out.sort((x, y) => x.family - y.family)
    if (options?.all) return callback(null, out)
    const first = out[0]
    return callback(null, first?.address, first?.family)
  })
}) as never

export const unmappedLookup = unmappedLookupWith(((...a: unknown[]) => (dnsLookup as (...x: unknown[]) => void)(...a)) as never)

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
    lookup: unmappedLookup,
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
