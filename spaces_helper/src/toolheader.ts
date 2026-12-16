// At-Mcp-Tool (lib/at_mcp/tool_header.ex): during an at_mcp tool call, the
// helper's requests to Delvetown's own PDS and AppView carry the tool's
// name. at_mcp decides both: a call made during a tool call, with the
// header on and the network delve, carries `atMcpTool` in its params, the
// tool's name and the origins (scheme, host and port, from at_mcp's
// configuration) it may go to. Nothing here adds an origin: not a DID
// document, a record or an answer. A call without it (sign-in, refresh,
// anything at_mcp asks outside a tool call) carries nothing, and nor does
// any request to another origin.
import { AsyncLocalStorage } from 'node:async_hooks'

export const HEADER = 'at-mcp-tool'

export type ToolCall = { name: string; origins: Set<string> }

const current = new AsyncLocalStorage<ToolCall | undefined>()

/** `scheme://host:port`, lower case, with the scheme's default port written out, as at_mcp writes it. */
export function origin(url: string): string | null {
  let u: URL
  try {
    u = new URL(url)
  } catch {
    return null
  }
  if (u.protocol !== 'http:' && u.protocol !== 'https:') return null
  const host = u.hostname.replace(/^\[(.*)\]$/, '$1').toLowerCase()
  const port = u.port || (u.protocol === 'https:' ? '443' : '80')
  return `${u.protocol}//${host}:${port}`
}

/** The tool call `params.atMcpTool` names, or undefined when it names none well formed. */
export function toolCall(params: Record<string, unknown> | undefined): ToolCall | undefined {
  const t = params?.atMcpTool as { name?: unknown; origins?: unknown } | undefined
  if (!t || typeof t.name !== 'string' || !/^[a-z0-9_]{1,64}$/.test(t.name) || !Array.isArray(t.origins)) return undefined
  const origins = new Set(t.origins.filter((o): o is string => typeof o === 'string'))
  return origins.size ? { name: t.name, origins } : undefined
}

/** Runs `fn` as part of `call` (or of none), and everything it starts with it. */
export function within<T>(call: ToolCall | undefined, fn: () => T): T {
  return current.run(call, fn)
}

/** Sets the header on `req` when it is part of a tool call and goes to one of its origins. */
export function mark(req: Request): void {
  const call = current.getStore()
  if (!call) return
  const to = origin(req.url)
  if (to && call.origins.has(to)) req.headers.set(HEADER, call.name)
  else req.headers.delete(HEADER)
}
