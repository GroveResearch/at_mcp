// Each failure the helper answers, in at_mcp's classes (errors.ts), from
// whatever a call threw. Its own module so that spaces.ts can read a
// failure's class without importing main.ts.
import { HelperError } from './errors.ts'

const SESSION_ERRORS = ['TokenRefreshError', 'TokenRevokedError', 'TokenInvalidError', 'AuthMethodUnsatisfiableError']

// The name of an OAuth session error among `err`'s causes, if any.
function sessionErrorIn(err: unknown): string | null {
  let e = (err as { cause?: unknown })?.cause
  for (let i = 0; e && i < 4; i++) {
    const n = errorName(e)
    if (SESSION_ERRORS.includes(n)) return n
    e = (e as { cause?: unknown }).cause
  }
  return null
}

// An error's class name: oauth-client's TokenRefreshError leaves `name` as
// "Error", so its constructor's name says what it is.
function errorName(e: unknown): string {
  const n = (e as { name?: unknown })?.name
  const c = (e as { constructor?: { name?: unknown } })?.constructor?.name
  if (typeof c === 'string' && SESSION_ERRORS.includes(c)) return c
  return typeof n === 'string' ? n : ''
}

/**
 * Each failure in at_mcp's classes. An XRPC error from a server is a
 * refusal (it answered, and said no), with its name as the code; 401s and
 * the session errors of oauth-client are `auth_refused`; anything else
 * (network, timeouts, our own faults) is `indeterminate`.
 */
export function classify(err: unknown) {
  if (err instanceof HelperError) {
    return { code: -32000, message: err.message, data: { class: err.failureClass, code: err.code, ...(err.details ?? {}) } }
  }
  // The helper's own answer from inside a library's fetch that wrapped it:
  // the guard's refusal (guard.ts, `host_refused`: nothing was sent), or a
  // refresh of the session that got no answer (oauth.ts, `refresh_unknown`,
  // in a Spaces call's session fetch, #476). Each is what it was.
  const guarded = refusalIn(err)
  if (guarded) return classify(guarded)
  const e = err as { name?: string; message?: string; error?: string; status?: number; code?: string }
  const name = errorName(err)
  if (SESSION_ERRORS.includes(name)) {
    return { code: -32000, message: e.message ?? name, data: { class: 'auth_refused', code: name } }
  }
  // The same session error, from inside an XRPC call's fetch: lex-rpc wraps
  // what the OAuth session's fetchHandler threw ("Unexpected fetchHandler()
  // error: The session was deleted by another process"). The session's
  // tokens are got (or refreshed after a 401) before the request is sent or
  // once it was refused, so nothing was applied: auth_refused, as unwrapped,
  // not indeterminate.
  const sessionCause = sessionErrorIn(err)
  if (name === 'XrpcFetchError' && sessionCause) {
    return { code: -32000, message: e.message ?? name, data: { class: 'auth_refused', code: sessionCause } }
  }
  // A DID the directory has no identity for (as for a made-up group): its
  // answer, so a refusal, not a failure to get one. A directory that fails
  // stays indeterminate.
  // Only an answer counts: the directory said 404 or 410, or the DID is not
  // one at all. A fetch that failed is also a did-fetch-error (status 400,
  // from no response): that stays indeterminate.
  const did = err as { did?: unknown; code?: unknown; status?: unknown; cause?: { response?: { status?: unknown } } }
  if (typeof did?.did === 'string' && typeof did.code === 'string') {
    const answered = did.cause?.response?.status
    const gone = did.code === 'did-fetch-error' && (answered === 404 || answered === 410)
    const invalid = did.code === 'did-invalid' || did.code === 'did-method-invalid'
    if (gone || invalid) {
      return { code: -32000, message: `${did.did} has no identity at its directory: ${e.message ?? did.code}`, data: { class: 'refused', code: 'DidNotFound', status: typeof answered === 'number' ? answered : 400 } }
    }
  }
  if (name === 'PrivateFileError') {
    return { code: -32000, message: e.message ?? name, data: { class: 'refused', code: e.code } }
  }
  if (name === 'TypeError' && /space|collection/i.test(e.message ?? '')) {
    return { code: -32000, message: e.message ?? name, data: { class: 'refused', code: 'TypeError' } }
  }
  const status = typeof e?.status === 'number' ? e.status : undefined
  const xrpcError = typeof e?.error === 'string' ? e.error : undefined
  if (status !== undefined && xrpcError) {
    const cls = status === 401 ? 'auth_refused' : status >= 500 ? 'indeterminate' : 'refused'
    return { code: -32000, message: e.message ?? xrpcError, data: { class: cls, code: xrpcError, status } }
  }
  if (name === 'SpaceRepoVerificationError' || name === 'RepoGapError' || name === 'UnsupportedSpacePolicyError') {
    return { code: -32000, message: e.message ?? name, data: { class: 'refused', code: name } }
  }
  return { code: -32000, message: e?.message ?? String(err), data: { class: 'indeterminate', code: name || 'error' } }
}


function refusalIn(err: unknown): HelperError | null {
  let e = (err as { cause?: unknown })?.cause
  for (let i = 0; e && i < 6; i++) {
    if (e instanceof HelperError && (e.code === 'host_refused' || e.code === 'refresh_unknown')) return e
    e = (e as { cause?: unknown }).cause
  }
  return null
}
