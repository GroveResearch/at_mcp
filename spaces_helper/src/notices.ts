// A server's notice that a route is going away (Deprecation, Sunset,
// Delvetown-Notice, Link rel="deprecation"), read where each answer arrives:
// the helper's one fetch (main.ts). at_mcp names the headers at init and
// reads their values itself (lib/at_mcp/server_notice.ex), so the names and
// what they mean live there alone; the helper only hands back the values,
// with the answer of the call whose request got them.
import { AsyncLocalStorage } from 'node:async_hooks'

export type Notice = { url: string; headers: Record<string, string> }

/** The notices heard for the JSON-RPC call running in this async context. */
export const NoticeHeard = new AsyncLocalStorage<Notice[]>()

/**
 * The values of the headers `names` lists, when any is there. Whether they
 * make a notice (a Link alone doesn't) is at_mcp's to say.
 */
export function noticeOf(url: string, headers: Headers, names: string[]): Notice | null {
  const found: Record<string, string> = {}
  for (const name of names) {
    const value = headers.get(name)
    if (value !== null && value.trim() !== '') found[name] = value
  }
  if (Object.keys(found).length === 0) return null
  return { url, headers: found }
}

/** `sent`, with any notice its answer carries kept for the running call. */
export function noticed(url: string, sent: Promise<Response>, names: string[]): Promise<Response> {
  if (names.length === 0) return sent
  return sent.then((res) => {
    const store = NoticeHeard.getStore()
    if (store) {
      // A redirected answer is the last server's: its headers are filed
      // under its own address, not the one first asked.
      const notice = noticeOf(res.redirected && res.url ? res.url : url, res.headers, names)
      // At most a few per call: one per distinct answer is plenty.
      if (notice && store.length < 16) store.push(notice)
    }
    return res
  })
}
