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
// `trusted` origins are the operator's own, not ones a stranger's DID
// document named: this installation's group host and PLC directory, and the
// PDS of each account the helper holds a session for (#473). They are
// trusted by name: the address checks are skipped, so a PDS behind a
// transparent proxy whose DNS answers 198.18.0.0/15 is reached; but they
// still go over https only (unless `allowPrivate`), and no redirect is
// followed there either. Every other host keeps the whole guard.
//
// Behind a proxy that answers every DNS name with a fake address in
// 198.18.0.0/15 (many agent sandboxes, some VPNs), every host would be
// refused, a member's PDS among them (#550). There, and only there, an
// address in that range is the proxy's own door to the public host, so it is
// connected to: "there" is read from `fakeDnsProbe`, a name the operator
// chose and no DID document can (the PLC directory's), itself answering in
// that range. The range belongs to no host (RFC 2544), and every other private
// address stays refused. The address no longer tells a public host from one
// inside a network, so a name of the second kind (`localName`) is refused;
// which hosts the proxy itself reaches is the proxy's to decide.
//
// A refusal by the guard (http, or an address that isn't public) happens
// before anything is sent: it is thrown as `host_refused`, a refusal naming
// the host, never as a failure whose outcome is unknown.
import { lookup as dnsLookup, type LookupAddress } from 'node:dns'
import { isIPv4, isIPv6 } from 'node:net'
import { safeFetchWrap } from '@atproto-labs/fetch-node'
import ipaddr from 'ipaddr.js'
import { HelperError, refused } from './errors.ts'
import { hold, within } from './within.ts'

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

/**
 * Whether an address is public, by the rule at_mcp's own guard has
 * (`AtMcp.Spaces.Guard.public?/1`): an IPv4 address carried in IPv6
 * (`unmapAddress`) is judged as that IPv4 address; any other IPv6 address
 * only within 2000::/3, less documentation (2001:db8::/32, 3fff::/20),
 * 6to4 (2002::/16) and the IETF protocol assignments (2001::/23).
 */
export function publicAddress(address: string): boolean {
  let un: { address: string; family: 4 | 6 }
  try {
    un = unmapAddress(address)
    if (un.family === 4) return ipaddr.IPv4.parse(un.address).range() === 'unicast'
    const [a, b] = ipaddr.IPv6.parse(un.address).parts
    return (
      a >= 0x2000 &&
      a <= 0x3fff &&
      !((a === 0x2001 && b === 0x0db8) || (a === 0x2001 && b < 0x0200) || a === 0x2002 || (a === 0x3fff && b < 0x1000))
    )
  } catch {
    return false
  }
}

const FAKE_RANGE = ipaddr.IPv4.parseCIDR('198.18.0.0/15')

const fakeAddress = (address: string) => ipaddr.IPv4.isValidFourPartDecimal(address) && ipaddr.IPv4.parse(address).match(FAKE_RANGE)

/** `lookup`, refusing any name whose addresses aren't all in 198.18.0.0/15. */
const fakeOnly = (lookup: typeof unmappedLookup) =>
  ((hostname: string, options: { all?: boolean }, callback: (...a: unknown[]) => void) =>
    (lookup as unknown as typeof dnsLookup)(hostname, { ...options, all: true }, (err, addresses) => {
      if (err) return callback(err, options?.all ? [] : undefined, undefined)
      const all = addresses as unknown as LookupAddress[]
      if (!all.length || !all.every((a) => fakeAddress(a.address))) return callback(new Error('Hostname resolved to non-unicast address'), options?.all ? [] : undefined, undefined)
      if (options?.all) return callback(null, all)
      return callback(null, all[0].address, all[0].family)
    })) as never

const FAKE_DNS_MS = 60_000

const LOCAL_SUFFIXES = ['local', 'localhost', 'localdomain', 'internal', 'intranet', 'private', 'corp', 'lan', 'home', 'home.arpa']

/** A name used inside a network, not on the internet. As `local_name?/1` in lib/at_mcp/spaces/guard.ex. */
const localName = (hostname: string) => {
  const host = hostname.toLowerCase().replace(/\.$/, '')
  return !host.includes('.') || LOCAL_SUFFIXES.some((s) => host.endsWith(`.${s}`))
}

export const SPACES_MAX_ANSWER = 8 * 1024 * 1024
export const SPACES_TIMEOUT_MS = 10_000

/** The operator's own origins: a list, or asked per origin (`https://host[:port]`). */
export type Trusted = string[] | ((origin: string) => boolean | Promise<boolean>)

export function guardedFetch(
  fetch: typeof globalThis.fetch,
  {
    allowPrivate = false,
    trusted = [],
    maxAnswer = SPACES_MAX_ANSWER,
    timeout = SPACES_TIMEOUT_MS,
    lookup = unmappedLookup,
    fakeDnsProbe,
  }: { allowPrivate?: boolean; trusted?: Trusted; maxAnswer?: number; timeout?: number; lookup?: typeof unmappedLookup; fakeDnsProbe?: string } = {},
): typeof globalThis.fetch {
  const wrap = (options: { allowPrivateIps: boolean; allowIpHost: boolean; lookup: typeof unmappedLookup }) =>
    safeFetchWrap({
      fetch: fetch as never,
      ssrfProtection: true,
      allowHttp: allowPrivate,
      allowCustomPort: true,
      responseMaxSize: maxAnswer,
      timeout,
      // The redirect mode is always given here: manual, so none is followed.
      allowImplicitRedirect: true,
      ...options,
    })
  const safe = wrap({ allowPrivateIps: allowPrivate, allowIpHost: true, lookup })
  // For names alone: a literal address is never one the proxy answered. The
  // lookup made for the connection must itself answer in the range.
  const throughFakeDns = wrap({ allowPrivateIps: true, allowIpHost: false, lookup: fakeOnly(lookup) })
  const answersFake = (hostname: string) =>
    new Promise<boolean>((done) => (fakeOnly(lookup) as unknown as typeof dnsLookup)(hostname, { all: true }, (err) => done(!err)))
  let probed: { at: number; fake: Promise<boolean> } | undefined
  const fakeDns = async (url: URL) => {
    if (!fakeDnsProbe || allowPrivate || url.protocol !== 'https:' || url.hostname.startsWith('[') || isIPv4(url.hostname) || localName(url.hostname)) return false
    if (!probed || Date.now() - probed.at > FAKE_DNS_MS) probed = { at: Date.now(), fake: answersFake(fakeDnsProbe) }
    return (await probed.fake) && (await answersFake(url.hostname))
  }
  const listed = Array.isArray(trusted) ? new Set(trusted.map((o) => new URL(o).origin)) : undefined
  const isTrusted = async (url: URL) => {
    // By name, and over https only, unless http is allowed for a lane.
    if (url.protocol !== 'https:' && !allowPrivate) return false
    return listed ? listed.has(url.origin) : !!(await (trusted as Exclude<Trusted, string[]>)(url.origin))
  }
  return (async (input: RequestInfo | URL, init?: RequestInit) => {
    const url = new URL(input instanceof Request ? input.url : String(input))
    const sent = { ...(init ?? {}), redirect: 'manual' as const }
    // What goes on from here is a copy, whose signal only follows this one's.
    if (input instanceof Request) hold(input)
    if (await isTrusted(url)) {
      return fetch(input as never, { ...sent, signal: init?.signal ?? within(timeout, input instanceof Request ? input.signal : undefined) } as never)
    }
    // A literal IPv6 host is never looked up, so `unmappedLookup` never
    // sees it, and fetch-node's literal check takes ipaddr.js's word, which
    // calls the IPv4-compatible `::7f00:1` unicast. Judged here instead, as
    // at_mcp's own guard judges it (`publicAddress`).
    if (!allowPrivate && url.hostname.startsWith('[') && !publicAddress(url.hostname.slice(1, -1))) {
      throw refused(
        'host_refused',
        `at_mcp didn't connect to ${url.host}: Hostname is a non-unicast address. A host named by a DID document is reached only over https at a public address; nothing was sent.`,
        { host: url.host },
      )
    }
    try {
      return await ((await fakeDns(url)) ? throughFakeDns : safe)(input as never, sent as never)
    } catch (err) {
      const reason = guardRefusal(err)
      if (reason == null) throw err
      throw refused(
        'host_refused',
        `at_mcp didn't connect to ${url.host}: ${reason}. A host named by a DID document is reached only over https at a public address; nothing was sent. ` +
          `This installation's own group host, PLC directory and its accounts' own PDS are trusted by name; AT_MCP_SPACES_ALLOW_HTTP lifts the guard for a test network or staging lane.`,
        { host: url.host },
      )
    }
  }) as typeof globalThis.fetch
}

// The guard's own refusal among an error's causes, as its reason: a
// FetchRequestError of 400 or 403 is a policy check (the protocol, the
// address the name resolved to), made before any connection. Null for
// anything else (a timeout, a reset, an answer too big).
export function guardRefusal(err: unknown): string | null {
  for (let e: unknown = err, i = 0; e && i < 6; e = (e as { cause?: unknown }).cause, i++) {
    if (e instanceof HelperError) return null
    const x = e as { constructor?: { name?: string }; statusCode?: unknown; message?: unknown }
    // The connect-time lookup's refusal of what a name resolved to: a plain
    // Error, which the fetch layer labels 500.
    if (/^Hostname (resolved to non-unicast address|is not a public domain)$/.test(String(x.message ?? ''))) {
      return String(x.message)
    }
    // A literal address, refused as the connection is dispatched.
    const blocked = /^Blocked by url policy \([^)]*\): (.*)$/.exec(String(x.message ?? ''))
    if (blocked) return blocked[1]
    if (x.constructor?.name === 'FetchRequestError' && (x.statusCode === 400 || x.statusCode === 403)) {
      // undici's own failures it labels 400 aren't the guard's: a name DNS
      // doesn't know stays what it was.
      if (/^(Invalid hostname|failed to fetch the data URL)$/.test(String(x.message))) return null
      return String(x.message)
    }
  }
  return null
}
