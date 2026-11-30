// Every failure the helper answers carries at_mcp's own classes
// (AtMcp.Effects.Failure): `refused` (the request was understood and turned
// down, nothing happened), `auth_refused` (the credential itself was refused)
// and `indeterminate` (the outcome is unknown: for a write, it may have
// happened). A `code` names the cause.
export type FailureClass = 'refused' | 'auth_refused' | 'indeterminate'

export class HelperError extends Error {
  constructor(
    readonly failureClass: FailureClass,
    readonly code: string,
    message: string,
    readonly details?: Record<string, unknown>,
  ) {
    super(message)
    this.name = 'HelperError'
  }
}

export const refused = (code: string, message: string, details?: Record<string, unknown>) =>
  new HelperError('refused', code, message, details)

export const authRefused = (code: string, message: string, details?: Record<string, unknown>) =>
  new HelperError('auth_refused', code, message, details)

export const indeterminate = (code: string, message: string, details?: Record<string, unknown>) =>
  new HelperError('indeterminate', code, message, details)

// Why `url`'s host couldn't be reached, in a plain sentence, from what a
// fetch threw (undici's "fetch failed", with the cause beside it): never
// the error object, nor its stack.
export function unreached(url: URL | string, err: unknown): string {
  let host = 'the address'
  try {
    host = new URL(String(url)).host
  } catch {}
  const cause = (err as { cause?: { code?: unknown; message?: unknown } })?.cause
  const code = String(cause?.code ?? (err as { code?: unknown })?.code ?? '')
  const said = String(cause?.message ?? (err as { message?: unknown })?.message ?? '')
  if (/CERT|SELF_SIGNED|UNABLE_TO_VERIFY|ERR_TLS|ERR_SSL/.test(code) || /certificate|tls|ssl/i.test(said)) {
    return `Couldn't reach ${host} securely (its certificate isn't trusted here).`
  }
  if (code === 'ENOTFOUND' || code === 'EAI_AGAIN') return `Couldn't reach ${host}: DNS has no such name.`
  if (code === 'ECONNREFUSED') return `Couldn't reach ${host}: it refused the connection.`
  if (/TIMEOUT|ETIMEDOUT/.test(code) || (err as { name?: string })?.name === 'TimeoutError') {
    return `Couldn't reach ${host}: it didn't answer in time.`
  }
  if (code === 'ECONNRESET' || code === 'UND_ERR_SOCKET') return `Couldn't reach ${host}: it closed the connection before answering.`
  return `Couldn't reach ${host}.`
}
