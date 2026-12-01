// The helper's own requests, logged to the file at_mcp's AT_MCP_REQUEST_LOG
// names, one JSON line each, in at_mcp's format (lib/at_mcp/request_log.ex):
// when, method, host, NSID or path, status. Never a query, a header or a
// body, so never a token, a code or a password.
import { closeSync, fchmodSync, fstatSync, openSync, writeSync } from 'node:fs'

/** The calls a line is written with: a seam for the test of a chmod that fails. */
export const fsOps = { fchmodSync }

// Only at_mcp's user reads the file: a URL's path is logged, and a path may
// hold a secret. Each line opens the file (making it 0600 if it was moved
// or deleted), sets 0600 on that open file, checks it is 0600, and only then
// writes; anything that fails skips the line.
export function appendPrivate(file: string, data: string): boolean {
  let fd: number | undefined
  try {
    fd = openSync(file, 'a', 0o600)
    fsOps.fchmodSync(fd, 0o600)
    if ((fstatSync(fd).mode & 0o777) !== 0o600) return false
    writeSync(fd, data)
    return true
  } catch {
    return false
  } finally {
    if (fd !== undefined) closeSync(fd)
  }
}

export function line(req: { method: string; url: string }, startedMs: number, endedMs: number, status: number | null, failed?: string) {
  const u = new URL(req.url)
  const nsid = u.pathname.startsWith('/xrpc/') ? u.pathname.slice(6).split('/')[0] : null
  return {
    t: new Date(startedMs).toISOString(),
    end: new Date(endedMs).toISOString(),
    ms: endedMs - startedMs,
    actor: 'spaces_helper',
    method: req.method,
    host: u.host,
    status,
    url: `${u.protocol}//${u.host}${u.pathname}`,
    ...(nsid ? { nsid } : { path: u.pathname }),
    ...(failed ? { failed } : {}),
  }
}

export function logged(file: string, req: Request, sent: Promise<Response>): Promise<Response> {
  const started = Date.now()
  const write = (status: number | null, failed?: string) => {
    // A log that can't be written never fails the request.
    appendPrivate(file, JSON.stringify(line(req, started, Date.now(), status, failed)) + '\n')
  }
  return sent.then(
    (res) => {
      write(res.status)
      return res
    },
    (err) => {
      write(null, err instanceof Error ? err.name : 'error')
      throw err
    },
  )
}
