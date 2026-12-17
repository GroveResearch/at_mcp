// At-Mcp-Tool from the helper (src/toolheader.ts): a call at_mcp makes
// during a tool call names the tool, and only requests to the origins that
// call names carry it, redirects included; any other call carries nothing.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { mkdtemp } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { Helper } from '../src/main.ts'
import { origin, toolCall } from '../src/toolheader.ts'

const PDS = 'https://pds.delve.town'
const APPVIEW = 'http://127.0.0.1:2584'
const tool = { name: 'create_note', origins: ['https://pds.delve.town:443', 'http://127.0.0.1:2584'] }

async function helper() {
  const seen: { url: string; tool: string | null; authorization: string | null; method: string }[] = []
  const base = (async (input: Request) => {
    const req = input as Request
    seen.push({ url: req.url, tool: req.headers.get('at-mcp-tool'), authorization: req.headers.get('authorization'), method: req.method })
    const u = new URL(req.url)
    if (u.pathname === '/away') return new Response(null, { status: 302, headers: { location: 'https://elsewhere.example/landed' } })
    if (u.pathname === '/home') return new Response(null, { status: 307, headers: { location: `${APPVIEW}/xrpc/x` } })
    return new Response('{}', { status: 200 })
  }) as unknown as typeof globalThis.fetch
  const h = new Helper(() => {}, base)
  await h.handle(JSON.stringify({ jsonrpc: '2.0', id: 0, method: 'init', params: { stateDir: await mkdtemp(join(tmpdir(), 'toolheader-')), userAgent: 'at_mcp/9.9.9' } }))
  // A method that fetches what it is given, and says what params it saw.
  const fetchAll = async (p: Record<string, any>) => {
    for (const url of p.urls as string[]) await h.fetch!(url, { headers: { authorization: 'Bearer t' } })
    for (const url of (p.pinned ?? []) as string[]) await h.fetch!(url, { redirect: 'manual', dispatcher: {} } as RequestInit)
    return { keys: Object.keys(p).sort() }
  }
  h.methods['test.fetch'] = fetchAll
  // As a sign-in method would: never part of a tool call.
  h.methods['oauth.test'] = fetchAll
  const call = async (params: Record<string, unknown>, method = 'test.fetch') =>
    JSON.parse((await h.handle(JSON.stringify({ jsonrpc: '2.0', id: 1, method, params })))!)
  return { seen, call }
}

test('during a tool call, the tool goes to its origins and nowhere else; the handler never sees it', async () => {
  const { seen, call } = await helper()
  const out = await call({ urls: [`${PDS}/xrpc/a`, `${APPVIEW}/xrpc/b`, 'https://plc.directory/did:plc:x', 'https://groups.delve.town/xrpc/c', 'https://bsky.social/xrpc/d', 'http://pds.delve.town/xrpc/e', 'https://pds.delve.town:8443/xrpc/f'], atMcpTool: tool })
  assert.deepEqual(out.result.keys, ['urls'])
  assert.deepEqual(
    seen.map((s) => s.tool),
    ['create_note', 'create_note', null, null, null, null, null],
  )
})

test('outside a tool call, nothing', async () => {
  const { seen, call } = await helper()
  await call({ urls: [`${PDS}/xrpc/a`, `${APPVIEW}/xrpc/b`] })
  assert.deepEqual(seen.map((s) => s.tool), [null, null])
  // Malformed: no origins, or a name that isn't a tool's.
  await call({ urls: [`${PDS}/xrpc/a`], atMcpTool: { name: 'create_note', origins: [] } })
  await call({ urls: [`${PDS}/xrpc/a`], atMcpTool: { name: 'x\r\ny: z', origins: tool.origins } })
  assert.deepEqual(seen.map((s) => s.tool), [null, null, null, null])
})

test('a redirect to another host is followed without it, and without the credential', async () => {
  const { seen, call } = await helper()
  await call({ urls: [`${PDS}/away`, `${PDS}/home`], atMcpTool: tool })
  assert.deepEqual(
    seen.map((s) => [s.url, s.tool, s.authorization]),
    [
      [`${PDS}/away`, 'create_note', 'Bearer t'],
      ['https://elsewhere.example/landed', null, null],
      [`${PDS}/home`, 'create_note', 'Bearer t'],
      // To another configured origin: it goes on, decided again.
      [`${APPVIEW}/xrpc/x`, 'create_note', null],
    ],
  )
})

test('a request the guard pinned, and a sign-in, carry nothing even to its origins', async () => {
  const { seen, call } = await helper()
  await call({ urls: [], pinned: [`${PDS}/xrpc/a`], atMcpTool: tool })
  await call({ urls: [`${PDS}/xrpc/b`], atMcpTool: tool }, 'oauth.test')
  assert.deepEqual(seen.map((s) => s.tool), [null, null])
})

test('calls at once keep their own tool calls apart', async () => {
  const { seen, call } = await helper()
  await Promise.all([
    call({ urls: [`${PDS}/xrpc/one`], atMcpTool: { ...tool, name: 'get_notes' } }),
    call({ urls: [`${PDS}/xrpc/two`] }),
    call({ urls: [`${PDS}/xrpc/three`], atMcpTool: tool }),
  ])
  const by = Object.fromEntries(seen.map((s) => [new URL(s.url).pathname, s.tool]))
  assert.deepEqual(by, { '/xrpc/one': 'get_notes', '/xrpc/two': null, '/xrpc/three': 'create_note' })
})

test('origins are written as at_mcp writes them', () => {
  assert.equal(origin('https://PDS.delve.town/xrpc'), 'https://pds.delve.town:443')
  assert.equal(origin('http://[::1]:2583/x'), 'http://::1:2583')
  assert.equal(origin('file:///etc/passwd'), null)
  assert.equal(toolCall({ atMcpTool: { name: 'post', origins: 'https://pds.delve.town:443' } }), undefined)
})
