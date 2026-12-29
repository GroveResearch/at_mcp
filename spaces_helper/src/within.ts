/**
 * A signal that aborts after `ms`, or when one of `parents` does.
 *
 * In place of `AbortSignal.any([parent, AbortSignal.timeout(ms)])`: Node may
 * collect a combined signal while a request still waits on it, and then the
 * time limit never comes and a stalled server holds the whole call. Here
 * the timer holds the signal until it has aborted, and each parent holds it
 * by its listener. The reason is `AbortSignal.timeout`'s, or the parent's.
 */
export function within(ms: number, ...parents: (AbortSignal | undefined)[]): AbortSignal {
  const own = new AbortController()
  const timer = setTimeout(() => own.abort(new DOMException('The operation was aborted due to timeout', 'TimeoutError')), ms)
  timer.unref()
  own.signal.addEventListener('abort', () => clearTimeout(timer), { once: true })
  for (const parent of parents) {
    if (!parent) continue
    if (parent.aborted) {
      own.abort(parent.reason)
      break
    }
    parent.addEventListener('abort', () => own.abort(parent.reason), { once: true, signal: own.signal })
  }
  return own.signal
}

// Longer than any time limit a request here is given.
const HOLD_MS = 120_000

/**
 * Keeps a `Request` from being collected while its answer may still be
 * arriving. Its signal follows the one it was made with by a weak reference,
 * so a collected request's time limit is lost. A body's end isn't seen here,
 * so it is let go after a while, or by the function returned.
 */
export function hold(request: Request): () => void {
  const timer = setTimeout(() => held.delete(request), HOLD_MS)
  timer.unref()
  held.add(request)
  return () => {
    clearTimeout(timer)
    held.delete(request)
  }
}
const held = new Set<Request>()
