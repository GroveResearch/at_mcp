// A call made as the account's root: signed by its own key, the way the
// town PDS takes identity changes ("root-only
// identity routes"). The request carries the key's self-signed Welcome Mat
// token (`Authorization: DPoP <wm+jwt>`, `aud` the PDS's origin) and a DPoP
// proof from the same key with `ath` and the server's nonce: the shape
// signed authorize already uses, aimed at an XRPC route. No OAuth session
// is involved, so nothing delegated can make it.
import { dpopProof, loadKey, wmToken } from './keys.ts'
import { indeterminate, refused, unreached } from './errors.ts'

export type RootCall = {
  keyFile: string
  /** The full XRPC URL, e.g. https://pds.example/xrpc/town.delve.agent.declarePrincipal. */
  url: string
  method?: 'GET' | 'POST'
  body?: unknown
  /**
   * What the token binds besides the key and the service: the method's NSID
   * (`lxm`) and the request's identity fields (e.g. `principal`), since a
   * DPoP proof doesn't cover the body. The service requires them to match.
   */
  claims?: Record<string, unknown>
}

/** Answers the service's status and decoded body; never throws on an HTTP answer. */
export async function rootCall(
  fetch: typeof globalThis.fetch,
  c: RootCall,
  { allowHttp = false }: { allowHttp?: boolean } = {},
): Promise<{ status: number; body: unknown }> {
  let url: URL
  try {
    url = new URL(c.url)
  } catch {
    throw refused('invalid_url', `${c.url} isn't an address`)
  }
  if (url.protocol !== 'https:' && !(allowHttp && url.protocol === 'http:')) {
    throw refused('invalid_url', `${url.origin} isn't https`)
  }
  const method = c.method ?? 'POST'
  const key = await loadKey(c.keyFile)

  let nonce: string | undefined
  const lxm = url.pathname.startsWith('/xrpc/') ? url.pathname.slice('/xrpc/'.length) : undefined
  for (let attempt = 0; attempt < 2; attempt++) {
    // Good for 5 minutes at most; a fresh one per attempt, so a retry never
    // reuses a jti. It names the method and the fields that say what it is
    // for, so it can't be spent on another call.
    const token = await wmToken(key, url.origin, { expiresIn: 300, claims: { ...(c.claims ?? {}), ...(lxm ? { lxm } : {}) } })
    const proof = await dpopProof(key, method, url, { accessToken: token, nonce })
    let res: Response
    try {
      res = await fetch(url, {
        method,
        // A signed call goes where it was aimed or nowhere.
        redirect: 'error',
        headers: {
          authorization: `DPoP ${token}`,
          dpop: proof,
          accept: 'application/json',
          ...(c.body === undefined ? {} : { 'content-type': 'application/json' }),
        },
        body: c.body === undefined ? undefined : JSON.stringify(c.body),
      })
    } catch (err) {
      throw indeterminate('unreachable', unreached(url, err))
    }
    const body = await res.json().catch(() => ({}))
    const error = (body as { error?: unknown })?.error
    if ((res.status === 400 || res.status === 401) && error === 'use_dpop_nonce' && attempt === 0) {
      nonce = res.headers.get('dpop-nonce') ?? undefined
      continue
    }
    return { status: res.status, body }
  }
  throw refused('use_dpop_nonce', 'the server asked for a DPoP nonce twice')
}
