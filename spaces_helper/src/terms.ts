// Welcome Mat's ToS-gated validity (spec "ToS-gated validity"; the
// agent-authorization extension's "ToS-gated consent"): the self-signed
// `wm+jwt` carries `tos_hash`, base64url(SHA-256) of the UTF-8 text of the
// service's current terms, and a service that enforces it refuses any other
// hash with 401 `tos_changed`. The terms are read again before every signed
// authorize, so the hash sent is always that of the text the service serves
// at that moment: a change of terms is consented to by the next sign-in
// (the self-signed model's re-consent), never refused for a stale copy.
import { indeterminate } from './errors.ts'
import { tosHashOf } from './keys.ts'

/** Where Delvetown's PDS serves its agent terms (plain text, no auth). */
export const TERMS_PATH = '/tos'
/** Terms are a page of text; anything far larger is not terms. */
export const TERMS_MAX_BYTES = 256 * 1024

/**
 * The `tos_hash` of the terms `origin` serves now, or undefined when it
 * serves none (404: a server from before terms, which asks for no hash).
 * Any other answer is indeterminate, and nothing is signed.
 */
export async function currentTosHash(
  fetch: typeof globalThis.fetch,
  origin: string,
): Promise<string | undefined> {
  const url = new URL(TERMS_PATH, origin)
  const res = await fetch(url, { headers: { accept: 'text/plain' }, redirect: 'manual' })
  if (res.status === 404) {
    await res.body?.cancel().catch(() => {})
    return undefined
  }
  if (res.status !== 200) {
    await res.body?.cancel().catch(() => {})
    throw indeterminate(
      'terms_unavailable',
      `the service's terms at ${url} answered HTTP ${res.status}; nothing was signed`,
    )
  }
  const bytes = await readBounded(res, url)
  let text: string
  try {
    // Drops a leading byte-order mark, as fetch's text() does.
    text = new TextDecoder('utf-8', { fatal: true }).decode(bytes)
  } catch {
    throw indeterminate('terms_unavailable', `the service's terms at ${url} are not UTF-8 text; nothing was signed`)
  }
  return tosHashOf(text)
}

async function readBounded(res: Response, url: URL): Promise<Uint8Array> {
  const tooLarge = () =>
    indeterminate(
      'terms_unavailable',
      `the service's terms at ${url} are larger than ${TERMS_MAX_BYTES} bytes; nothing was signed`,
    )
  const declared = Number(res.headers.get('content-length'))
  if (declared > TERMS_MAX_BYTES) {
    await res.body?.cancel().catch(() => {})
    throw tooLarge()
  }
  if (!res.body) return new Uint8Array()
  const chunks: Uint8Array[] = []
  let size = 0
  const reader = res.body.getReader()
  for (;;) {
    const { done, value } = await reader.read()
    if (done) break
    size += value.byteLength
    if (size > TERMS_MAX_BYTES) {
      await reader.cancel().catch(() => {})
      throw tooLarge()
    }
    chunks.push(value)
  }
  const out = new Uint8Array(size)
  let at = 0
  for (const c of chunks) {
    out.set(c, at)
    at += c.byteLength
  }
  return out
}
