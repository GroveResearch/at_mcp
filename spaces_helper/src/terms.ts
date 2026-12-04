// The agent's consent to its PDS's agent terms, as Welcome Mat asks for it at
// signup: the login key signs the exact bytes the PDS serves at `/tos`
// (ES256, raw r||s, base64url). `requestAgent` checks the signature over the
// terms it serves now, so the bytes are fetched here, beside the signing,
// and nothing else is signed with the key this way. The key never leaves.
import { createHash, sign as nodeSign } from 'node:crypto'
import { loadKey } from './keys.ts'
import { indeterminate, refused, unreached } from './errors.ts'

/** The largest terms text the key signs: far beyond any real terms. */
const TERMS_MAX = 256 * 1024

const b64url = (b: Uint8Array) => Buffer.from(b).toString('base64url')

/** base64url(SHA-256) of the exact bytes the PDS served as its terms. */
export const tosHashOfBytes = (bytes: Uint8Array) => b64url(createHash('sha256').update(bytes).digest())

/** An ES256 signature (JWS form: raw r||s) over `bytes`. */
async function es256(privateKey: unknown, bytes: Uint8Array): Promise<string> {
  // jose gives a KeyObject on Node, a CryptoKey elsewhere.
  if (privateKey && typeof (privateKey as { type?: unknown }).type === 'string' && 'asymmetricKeyType' in (privateKey as object)) {
    return b64url(nodeSign('sha256', bytes, { key: privateKey as never, dsaEncoding: 'ieee-p1363' }))
  }
  const sig = await crypto.subtle.sign({ name: 'ECDSA', hash: 'SHA-256' }, privateKey as CryptoKey, new Uint8Array(bytes))
  return b64url(new Uint8Array(sig))
}

/** Whether `bytes` could be a JWS signing input: `base64url.base64url`. */
export function jwsShaped(bytes: Uint8Array): boolean {
  const text = Buffer.from(bytes).toString('latin1')
  return /^[A-Za-z0-9_-]*\.[A-Za-z0-9_-]*$/.test(text)
}

function originOf(of: string, allowHttp: boolean): URL {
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
 * Signs the terms `origin` serves at `/tos` with the key at `keyFile`.
 * Answers the signature and the terms' hash. A PDS without terms is
 * `terms_not_served` (signup goes without a signature there).
 */
export async function signTos(
  fetch: typeof globalThis.fetch,
  keyFile: string,
  origin: string,
  { allowHttp = false }: { allowHttp?: boolean } = {},
): Promise<{ tosSignature: string; tosHash: string }> {
  const base = originOf(origin, allowHttp)
  const key = await loadKey(keyFile)
  const url = new URL('/tos', base)
  let res: Response
  try {
    res = await fetch(url, { headers: { accept: 'text/plain' }, redirect: 'error' })
  } catch (err) {
    throw indeterminate('unreachable', unreached(url, err))
  }
  if (res.status === 404) throw refused('terms_not_served', `${base.origin} serves no agent terms (/tos)`)
  if (!res.ok) throw indeterminate('terms_unavailable', `${base.origin} answered ${res.status} for its terms`)
  const declared = Number(res.headers.get('content-length') ?? 0)
  if (declared > TERMS_MAX) throw refused('terms_refused', `${base.origin}'s terms are larger than ${TERMS_MAX} bytes`)
  const bytes = new Uint8Array(await res.arrayBuffer())
  if (bytes.byteLength > TERMS_MAX) throw refused('terms_refused', `${base.origin}'s terms are larger than ${TERMS_MAX} bytes`)
  // The key signs these bytes raw, as JWS signs `header.payload`. Terms
  // shaped like that (two base64url parts and a dot) would make the
  // signature a valid JWT, a wm+jwt or a DPoP proof the PDS's operator
  // wrote, so they are refused: real terms are prose.
  if (jwsShaped(bytes)) throw refused('terms_refused', `${base.origin}'s terms are shaped like a signed token, so the key doesn't sign them`)
  return { tosSignature: await es256(key.privateKey, bytes), tosHash: tosHashOfBytes(bytes) }
}
