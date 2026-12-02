// Welcome Mat signup (spec 1.1, "enrollment flow"), as the town PDS serves
// it (delvetown-atproto#447): the agent reads the terms, signs their bytes
// with its own key, makes its self-signed access token bound to those
// terms, and registers with a DPoP proof of the key. The key never leaves:
// only its public half (in the proof), the signature and the token do.
//
// Re-consent is the same request with the same key and no `ref`, after the
// terms changed: the server finds the key's account and records the new
// terms. It is never sent on the agent's behalf without being asked for.
import { createHash, sign as nodeSign } from 'node:crypto'
import { dpopProof, loadKey, wmToken } from './keys.ts'
import { indeterminate, refused, unreached } from './errors.ts'

export type Signup = {
  /** The service's origin, e.g. https://pds.delve.town. */
  origin: string
  keyFile: string
  /** The entry URL the agent was handed, verbatim (its fragment included). */
  ref?: string
  handle?: string
  /** A terms change: same key, no ref, no handle. */
  reconsent?: boolean
}

export type Signed = { did: string; handle: string; tosHash: string; accessToken: string }

const b64url = (b: Uint8Array) => Buffer.from(b).toString('base64url')

/** base64url(SHA-256) of the exact bytes the service served as its terms. */
export const tosHashOfBytes = (bytes: Uint8Array) => b64url(createHash('sha256').update(bytes).digest())

/** An ES256 signature (JWS form: raw r||s) over `bytes`. */
async function es256(privateKey: unknown, bytes: Uint8Array): Promise<string> {
  // jose gives a KeyObject on Node, a CryptoKey elsewhere.
  if (privateKey && typeof (privateKey as { type?: unknown }).type === 'string' && 'asymmetricKeyType' in (privateKey as object)) {
    return b64url(nodeSign('sha256', bytes, { key: privateKey as never, dsaEncoding: 'ieee-p1363' }))
  }
  const sig = await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, privateKey as CryptoKey, new Uint8Array(bytes))
  return b64url(new Uint8Array(sig))
}

function origin(of: string, allowHttp: boolean): URL {
  let url: URL
  try {
    url = new URL(of)
  } catch {
    throw refused('invalid_origin', `${of} isn't an address`)
  }
  if (url.protocol !== 'https:' && !(allowHttp && url.protocol === 'http:')) {
    throw refused('invalid_origin', `${url.origin} isn't https`)
  }
  return new URL(url.origin)
}

/**
 * Signs up (or re-consents) with the key at `keyFile`. Answers the account
 * and the terms hash it consented to. Each refusal keeps the service's
 * error name as its code and its message.
 */
export async function signup(
  fetch: typeof globalThis.fetch,
  s: Signup,
  { allowHttp = false }: { allowHttp?: boolean } = {},
): Promise<Signed> {
  const base = origin(s.origin, allowHttp)
  const key = await loadKey(s.keyFile)

  const tosUrl = new URL('/tos', base)
  let tos: Response
  try {
    tos = await fetch(tosUrl, { headers: { accept: 'text/plain' } })
  } catch (err) {
    throw indeterminate('unreachable', unreached(tosUrl, err))
  }
  if (tos.status === 404) throw refused('signup_not_served', `${base.origin} doesn't offer Welcome Mat signup (no /tos)`)
  if (!tos.ok) throw indeterminate('terms_unavailable', `${base.origin} answered ${tos.status} for its terms`)
  const bytes = new Uint8Array(await tos.arrayBuffer())
  const tosHash = tosHashOfBytes(bytes)

  const tosSignature = await es256(key.privateKey, bytes)
  const accessToken = await wmToken(key, base.origin, { tosHash })
  const body: Record<string, unknown> = { tos_signature: tosSignature, access_token: accessToken }
  if (!s.reconsent) {
    if (s.ref) body.ref = s.ref
    if (s.handle) body.handle = s.handle
  }

  const url = new URL('/signup', base)
  let nonce: string | undefined
  for (let attempt = 0; attempt < 2; attempt++) {
    const proof = await dpopProof(key, 'POST', url, { nonce })
    let res: Response
    try {
      res = await fetch(url, {
        method: 'POST',
        headers: { 'content-type': 'application/json', accept: 'application/json', dpop: proof },
        body: JSON.stringify(body),
      })
    } catch (err) {
      throw indeterminate('unreachable', unreached(url, err))
    }
    const answer = (await res.json().catch(() => ({}))) as Record<string, unknown>
    if (res.ok) {
      const did = answer.did
      const handle = answer.handle
      if (typeof did !== 'string' || !did.startsWith('did:') || typeof handle !== 'string') {
        throw indeterminate('unreadable_answer', 'the signup answer had no DID and handle')
      }
      return { did, handle, tosHash, accessToken }
    }
    const error = typeof answer.error === 'string' ? answer.error : String(res.status)
    const message = typeof answer.message === 'string' ? answer.message : `${base.origin} answered ${res.status}`
    if (error === 'use_dpop_nonce' && attempt === 0) {
      nonce = res.headers.get('dpop-nonce') ?? undefined
      continue
    }
    if (res.status === 404) throw refused('signup_not_served', `${base.origin} doesn't offer Welcome Mat signup`)
    if (res.status === 429) {
      throw refused('RateLimitExceeded', message, { retryAfter: res.headers.get('retry-after') ?? undefined })
    }
    // A 5xx other than a closed signup: the account may exist; the same key
    // resumes it.
    if (res.status >= 500 && error !== 'SignupsClosed') throw indeterminate(error, message)
    throw refused(error, message, { status: res.status })
  }
  throw refused('use_dpop_nonce', 'the server asked for a DPoP nonce twice')
}
