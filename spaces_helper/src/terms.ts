// Welcome Mat's ToS-gated validity (spec "ToS-gated validity"; the
// agent-authorization extension's "ToS-gated consent"): the self-signed
// `wm+jwt` carries `tos_hash`, base64url(SHA-256) of the UTF-8 text of the
// service's current terms, and a service that enforces it refuses any other
// hash with 401 `tos_changed`.
//
// at_mcp never accepts terms by itself. Accepting a service's terms is for
// the person responsible for the account (as joining delve.town is, in
// endpoints.ex): they read the text with `at_mcp-accounts terms` and accept
// exactly that text with `--reconsent HASH`, which records its hash for the
// server. A sign-in never claims more consent than was given: it sends the
// hash of the terms served now only if that is the hash accepted; otherwise
// the last hash accepted (consent to the earlier terms), or none, with a
// warning. The server decides whether that is enough: an enforcing one
// answers tos_changed, and the sign-in is refused with what to run.
import { basename, dirname } from 'node:path'
import { refused, indeterminate, HelperError } from './errors.ts'
import { PrivateFileError, readPrivateJson, writePrivateJson } from './files.ts'
import { tosHashOf } from './keys.ts'
import { withFileLock } from './lock.ts'

/** Where Delvetown's PDS serves its agent terms (plain text, no auth). */
export const TERMS_PATH = '/tos'
/**
 * Terms are a page of text; anything far larger is not terms. The PDS
 * refuses to serve larger (`AGENT_TERMS_MAX_BYTES`): keep the two equal.
 */
export const TERMS_MAX_BYTES = 256 * 1024

export type Terms = { origin: string; url: string; text: string; hash: string }

/**
 * The terms `origin` serves now, or undefined when it serves none (404: a
 * server from before terms, which asks for no hash). Any other answer,
 * including one that isn't `text/plain`, is indeterminate.
 */
export async function fetchTerms(
  fetch: typeof globalThis.fetch,
  origin: string,
): Promise<Terms | undefined> {
  const url = new URL(TERMS_PATH, origin)
  const unavailable = (why: string) =>
    indeterminate('terms_unavailable', `the service's terms at ${url} ${why}; nothing was signed`)
  const res = await fetch(url, { headers: { accept: 'text/plain' }, redirect: 'manual' })
  if (res.status === 404) {
    await res.body?.cancel().catch(() => {})
    return undefined
  }
  if (res.status !== 200) {
    await res.body?.cancel().catch(() => {})
    throw unavailable(`answered HTTP ${res.status}`)
  }
  // A page in front of the server (a web site's own terms page, a catch-all)
  // is not the text the server hashes.
  const type = (res.headers.get('content-type') ?? '').split(';')[0].trim().toLowerCase()
  if (type !== 'text/plain') {
    await res.body?.cancel().catch(() => {})
    throw unavailable(`are ${type || 'of no content type'}, not text/plain`)
  }
  const bytes = await readBounded(res, () => unavailable(`are larger than ${TERMS_MAX_BYTES} bytes`))
  let text: string
  try {
    // Drops a leading byte-order mark, as fetch's text() does.
    text = new TextDecoder('utf-8', { fatal: true }).decode(bytes)
  } catch {
    throw unavailable('are not UTF-8 text')
  }
  // What the person accepting reads in a terminal must be what is hashed.
  const hidden = hiddenCharacter(text)
  if (hidden) {
    throw unavailable(
      `contain ${hidden.name} at character ${hidden.offset} (line ${hidden.line}), which a terminal would not show as written`,
    )
  }
  return { origin: new URL(origin).origin, url: url.toString(), text, hash: tosHashOf(text) }
}

/**
 * The first character that would make the terms read differently from what
 * is hashed: a control character other than tab and newline (a carriage
 * return only before a newline), a bidirectional embedding, override or
 * isolate, or a zero-width or invisible format character. The PDS refuses
 * the same set at start-up (`hiddenCharacter` in
 * packages/pds/src/agent-terms.ts): keep them equal.
 */
export function hiddenCharacter(text: string): { name: string; offset: number; line: number } | undefined {
  let line = 1
  const chars = [...text]
  for (let i = 0; i < chars.length; i++) {
    const c = chars[i].codePointAt(0)!
    if (c === 0x0a) {
      line++
      continue
    }
    if (c === 0x09) continue
    if (c === 0x0d && chars[i + 1] === '\n') continue
    const control = c < 0x20 || (c >= 0x7f && c <= 0x9f)
    const bidi = (c >= 0x202a && c <= 0x202e) || (c >= 0x2066 && c <= 0x2069)
    // Zero-width and invisible format characters: a soft hyphen, zero-width
    // space, non-joiner and joiner, word joiner and invisible operators, and
    // a byte-order mark anywhere but the start (dropped there). LRM and RLM
    // (U+200E, U+200F) stay allowed: they can't reorder text.
    const invisible =
      c === 0x00ad ||
      (c >= 0x200b && c <= 0x200d) ||
      (c >= 0x2060 && c <= 0x2064) ||
      c === 0xfeff
    if (control || bidi || invisible) return { name: `U+${c.toString(16).toUpperCase().padStart(4, '0')}`, offset: i, line }
  }
  return undefined
}

export async function readBounded(
  res: Response,
  tooLarge: () => HelperError,
  max = TERMS_MAX_BYTES,
): Promise<Uint8Array> {
  const declared = Number(res.headers.get('content-length'))
  if (declared > max) {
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
    if (size > max) {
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

type Accepted = Record<string, { hash: string; acceptedAt: string }>

/**
 * The terms the person responsible accepted, per server origin, in one
 * 0600 file of the installation's state folder: shared by every account on
 * that server, by the service, and by `at_mcp-accounts` (its pairing and key
 * checks run helpers of their own, told this file by `termsFile`).
 */
export class AcceptedTerms {
  /** `terms-accepted.json` in at_mcp's state folder, unless told another */
  constructor(readonly path: string) {}

  async #read(): Promise<Accepted> {
    try {
      return await readPrivateJson<Accepted>(this.path)
    } catch (err) {
      if (err instanceof PrivateFileError && err.code === 'file_missing') return {}
      if ((err as NodeJS.ErrnoException)?.code === 'ENOENT') return {}
      throw err
    }
  }

  async get(origin: string): Promise<string | undefined> {
    return (await this.#read())[new URL(origin).origin]?.hash
  }

  async set(origin: string, hash: string, now = new Date()): Promise<void> {
    await withFileLock(dirname(this.path), basename(this.path), async () => {
      const all = await this.#read()
      all[new URL(origin).origin] = { hash, acceptedAt: now.toISOString() }
      await writePrivateJson(this.path, all)
    })
  }
}

/** The server, as people know it: Delvetown for delve.town's hosts. */
export function serverName(origin: string): string {
  const host = new URL(origin).hostname
  return host === 'delve.town' || host.endsWith('.delve.town') ? 'Delvetown' : host
}

/** The commands the person responsible runs to read and accept the terms. */
export function reconsentCommands(origin: string, hash?: string): string {
  const service = new URL(origin).origin
  return `at_mcp-accounts terms --service ${service}, then at_mcp-accounts terms --service ${service} --reconsent ${hash ?? '<hash>'}`
}

/** A sign-in refused because the terms served aren't the ones accepted. */
export function notAccepted(terms: { origin: string; hash?: string }, accepted: string | undefined) {
  const name = serverName(terms.origin)
  const what =
    accepted === undefined
      ? `${name}'s agent terms have not been accepted on this installation`
      : `${name}'s agent terms changed`
  return refused(
    'terms_not_accepted',
    `${what}; the person responsible for this agent must review and accept them: ${reconsentCommands(terms.origin)}.`,
    { origin: new URL(terms.origin).origin, served: terms.hash ?? null, accepted: accepted ?? null },
  )
}
