// What reading a busy group costs, before and after a change: requests by
// route, bytes downloaded, time per read, and the PDS's CPU time, against the
// reference PDS on localhost with throwaway accounts.
//
//   node --experimental-transform-types --no-warnings measure/group_reads.ts \
//     --atproto <built atproto checkout> [--before <at_mcp checkout>] \
//     [--writers 6] [--posts 200] [--reads 20]
//
// The atproto checkout is one `scripts/e2e.sh --build-only` builds, or any
// with packages/dev-env built. --before is another checkout of at_mcp (with
// `npm ci` run in its spaces_helper), such as main in a git worktree.
import { fork } from 'node:child_process'
import { parseArgs } from 'node:util'
import { resolve } from 'node:path'
import { pathToFileURL } from 'node:url'

const { values: o } = parseArgs({
  options: {
    atproto: { type: 'string' },
    before: { type: 'string' },
    writers: { type: 'string', default: '6' },
    posts: { type: 'string', default: '200' },
    reads: { type: 'string', default: '20' },
  },
})
if (!o.atproto) throw new Error('--atproto is needed: a built atproto checkout')
const [writers, posts, reads] = [Number(o.writers), Number(o.posts), Number(o.reads)]

const child = fork(new URL('./pds.mjs', import.meta.url), [resolve(o.atproto)], { stdio: ['ignore', 'ignore', 'inherit', 'ipc'] })
const reply = <T>() => new Promise<T>((ok, no) => { child.once('message', (m) => ok(m as T)); child.once('exit', (c) => no(new Error(`the PDS exited (${c})`))) })
const { pds, plc } = await reply<{ pds: string; plc: string }>()
const cpu = async () => { child.send('cpu'); return (await reply<{ cpuMs: number }>()).cpuMs }

const call = async (method: string, body: unknown, token?: string) => {
  const res = await fetch(`${pds}/xrpc/${method}`, {
    method: 'POST',
    headers: { 'content-type': 'application/json', ...(token ? { authorization: `Bearer ${token}` } : {}) },
    body: JSON.stringify(body),
  })
  const text = await res.text()
  if (!res.ok) throw new Error(`${method}: ${res.status} ${text}`)
  return text ? JSON.parse(text) : {}
}
type Account = { did: string; accessJwt: string }
const account = (name: string): Promise<Account> =>
  call('com.atproto.server.createAccount', { handle: `${name}.test`, email: `${name}@example.test`, password: 'measure-only' })

const TYPE = 'town.delve.space.feed'
const POST = 'town.delve.feed.post'
const group = await account('measure-group')
const reader = await account('measure-reader')
const members: Account[] = []
for (let i = 0; i < writers; i++) members.push(await account(`measure-writer${i}`))
const { space } = await call('com.atproto.space.createSpace', { spaceType: TYPE, skey: 'general', policy: { $type: 'com.atproto.memberspace.policy' } }, group.accessJwt)
await call('com.atproto.memberspace.putMembers', { space, members: [reader, ...members].map(({ did }) => ({ did, read: true, write: true })) }, group.accessJwt)
const text = (i: number) => `Post ${i}. ${'A group post of a usual length, a few sentences long. '.repeat(6)}`
const write = (m: Account, i: number) =>
  call('com.atproto.space.createRecord', { space, repo: m.did, collection: POST, record: { $type: POST, text: text(i), createdAt: new Date().toISOString() } }, m.accessJwt)
await Promise.all(members.map(async (m) => {
  for (let from = 0; from < posts; from += 100) {
    const writes = Array.from({ length: Math.min(100, posts - from) }, (_, i) => ({
      $type: 'com.atproto.space.applyWrites#create', collection: POST,
      value: { $type: POST, text: text(from + i), createdAt: new Date().toISOString() },
    }))
    await call('com.atproto.space.applyWrites', { space, repo: m.did, writes }, m.accessJwt)
  }
}))

// One helper's Spaces, reading as `reader`, with every request to the PDS counted.
async function helper(checkout: string) {
  const { Spaces } = await import(pathToFileURL(`${checkout}/spaces_helper/src/spaces.ts`).href)
  const seen = { routes: {} as Record<string, number>, bytes: 0 }
  const counted = (async (input: RequestInfo | URL, init?: RequestInit) => {
    const req = new Request(input as RequestInfo, init)
    const res = await fetch(req)
    if (!req.url.startsWith(pds)) return res
    const route = new URL(req.url).pathname.replace('/xrpc/com.atproto.space.', '')
    seen.routes[route] = (seen.routes[route] ?? 0) + 1
    const body = await res.arrayBuffer()
    seen.bytes += body.byteLength
    return new Response(body, { status: res.status, headers: res.headers })
  }) as typeof globalThis.fetch
  const spaces = new Spaces({ stateDir: '/nonexistent', fetch: counted, plcDirectoryUrl: plc, inboxReaders: [] }, {
    sessionKey: async () => 'key',
    session: async (did: string) => ({
      did,
      fetchHandler: (path: string, init: RequestInit) => {
        const headers = new Headers(init.headers)
        headers.set('authorization', `Bearer ${reader.accessJwt}`)
        return counted(new URL(path, pds), { ...init, headers })
      },
    }),
  })
  return { spaces, seen }
}

const digest = (all: { records: { uri?: string; cid?: string }[] }) => all.records.map((r) => `${r.uri} ${r.cid}`).join('\n')
const rows: Record<string, unknown>[] = []
const checkouts: [string, string][] = [...(o.before ? [['before', resolve(o.before)] as [string, string]] : []), ['after', resolve(import.meta.dirname, '../..')]]
const answers: Record<string, string> = {}
const open = [] as { name: string; h: Awaited<ReturnType<typeof helper>> }[]
for (const [name, dir] of checkouts) open.push({ name, h: await helper(dir) })

async function measure(name: string, what: string, h: Awaited<ReturnType<typeof helper>>, n: number, between?: (i: number) => Promise<unknown>) {
  h.seen.routes = {}
  h.seen.bytes = 0
  const times: number[] = []
  let server = 0
  let got
  for (let i = 0; i < n; i++) {
    await between?.(i)
    const c = await cpu()
    const t = performance.now()
    got = await h.spaces.all(reader.did, space, { limit: 100_000 })
    times.push(performance.now() - t)
    server += (await cpu()) - c
  }
  times.sort((a, b) => a - b)
  const per = Object.entries(h.seen.routes).map(([r, c]) => `${r} ${+(c / n).toFixed(2)}`).join(', ')
  rows.push({ read: what, version: name, 'requests per read': per, 'KB per read': +(h.seen.bytes / n / 1024).toFixed(1), 'median ms': +times[n >> 1].toFixed(1), 'PDS CPU ms per read': +(server / n).toFixed(1) })
  answers[`${what} ${name}`] = digest(got)
}

for (const { name, h } of open) await measure(name, 'first', h, 1)
for (const { name, h } of open) await measure(name, 'nothing changed', h, reads)
let n = posts
for (const { name, h } of open) await measure(name, 'one writer posted', h, reads, () => write(members[n % writers], n++))
// Both versions, on the same state, answer the same records in the same order.
const same = new Set(await Promise.all(open.map(async ({ h }) => digest(await h.spaces.all(reader.did, space, { limit: 100_000 })))))

// What one request of each kind costs the PDS, one at a time.
const { h } = open[open.length - 1]
const s = await h.spaces.open(reader.did, space)
const repo = members[0].did
const snap = await Object.getPrototypeOf(Object.getPrototypeOf(s)).getRepoSnapshot.call(s, { repo })
const lookup = () => null
const each = async (what: string, n: number, one: () => Promise<unknown>) => {
  for (let i = 0; i < 20; i++) await one()
  h.seen.bytes = 0
  const c = await cpu()
  const t = performance.now()
  for (let i = 0; i < n; i++) await one()
  costs.push({ request: what, 'PDS CPU ms': +(((await cpu()) - c) / n).toFixed(2), 'ms end to end': +((performance.now() - t) / n).toFixed(2), KB: +(h.seen.bytes / n / 1024).toFixed(2) })
}
const costs: Record<string, unknown>[] = []
await each(`getRepo (${snap.records.length} records)`, 150, () => s.getRepo({ repo }).then(async (r: { records: AsyncIterable<unknown> }) => { for await (const _ of r.records); }))
await each('listWriters', 150, () => s.listWriters({}))
await each('listRepoOps, nothing changed', 150, () => s.syncRepo({ repo, head: snap.head, lookup }))
await write(members[0], n)
await each('listRepoOps, one new post', 150, () => s.syncRepo({ repo, head: snap.head, lookup }))

console.log(`${writers} writers, ${posts} posts each, ${reads} reads of each kind`)
console.table(rows)
console.table(costs)
console.log(open.length > 1 ? `same records in the same order: ${same.size === 1}` : '')
if (same.size !== 1) process.exitCode = 1
child.send('close')
