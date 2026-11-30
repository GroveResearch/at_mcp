// AT_MCP_ALLOWED_HOSTS, as at_mcp passes it at init (AtMcp.Outbound): with a
// list, every request goes only to a host that matches one of its patterns,
// checked by the name in the URL before anything is looked up or connected.
// `localhost` matches that host exactly; `*.example` matches any host below
// `example`, not `example` itself. Ports aren't part of a pattern.
import { HelperError } from './errors.ts'

const REDIRECTS = new Set([301, 302, 303, 307, 308])
const MAX_REDIRECTS = 20

const normalize = (host: string) =>
  host.toLowerCase().replace(/^\[/, '').replace(/\]$/, '').replace(/\.$/, '')

export function allowedHost(host: string, patterns: readonly string[]): boolean {
  const h = normalize(host)
  if (h === '') return false
  return patterns.some((p) => (p.startsWith('*.') ? h.endsWith(p.slice(1)) : h === p))
}

export const hostRefused = (host: string) =>
  new HelperError(
    'refused',
    'host_not_allowed',
    `at_mcp didn't connect to "${host}": it isn't in AT_MCP_ALLOWED_HOSTS, so the request was refused before any lookup or connection`,
    { host },
  )

function check(url: string | URL, patterns: readonly string[]) {
  const host = new URL(url).hostname
  if (!allowedHost(host, patterns)) throw hostRefused(normalize(host))
}

// Headers that carry a credential, and so never go to another origin.
const CREDENTIALS = ['authorization', 'dpop', 'cookie', 'proxy-authorization']

// `base` with every request checked. A redirect `base` would follow on its
// own is followed here instead, one hop at a time, so each next host is
// checked before it is reached. `manual` and `error` are left to `base`: a
// caller that follows a redirect itself fetches it through this again.
//
// A hop to another origin is followed only for a request that carries no
// credential and no body. One that does gets the redirect itself back, as
// with `manual`, so nothing it carries (Authorization, DPoP, cookies, a
// signed body) goes anywhere but the origin it was made for.
export function guardedFetch(
  base: typeof globalThis.fetch,
  patterns: readonly string[],
): typeof globalThis.fetch {
  return async (input, init) => {
    let req = new Request(input as RequestInfo, init)
    check(req.url, patterns)
    const mode = init?.redirect ?? (input instanceof Request ? input.redirect : 'follow')
    if (mode !== 'follow') return base(req, { redirect: mode })

    for (let hop = 0; ; hop++) {
      // Kept for a 307 or 308, which repeat the request, body and all.
      const again = req.clone()
      const res = await base(req, { redirect: 'manual' })
      const location = res.headers.get('location')
      if (!REDIRECTS.has(res.status) || location === null) return res
      if (hop >= MAX_REDIRECTS) throw new TypeError('fetch failed: too many redirects')

      const next = new URL(location, again.url)
      check(next, patterns)
      const credentialed =
        CREDENTIALS.some((h) => again.headers.has(h)) || (again.method !== 'GET' && again.method !== 'HEAD')
      if (next.origin !== new URL(again.url).origin && credentialed) return res

      const same = res.status === 307 || res.status === 308
      const asGet = !same && (res.status === 303 || again.method === 'POST')
      const headers = new Headers(again.headers)
      // A request turned into a GET drops its body's headers, as fetch does.
      if (asGet) {
        for (const h of ['content-type', 'content-length', 'content-encoding', 'content-language', 'content-location']) {
          headers.delete(h)
        }
      }
      req = new Request(next, {
        method: asGet ? 'GET' : again.method,
        headers,
        body: asGet || again.method === 'GET' || again.method === 'HEAD' ? undefined : again.body,
        // A body carried over is a stream, which fetch only sends half-duplex.
        ...(asGet ? {} : { duplex: 'half' }),
      } as RequestInit)
    }
  }
}
