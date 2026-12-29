import { test } from 'node:test'
import assert from 'node:assert/strict'
import { KEPT, KeptRepos } from '../src/kept.ts'
import type { Spaces } from '../src/spaces.ts'
import { GROUP, SPACE, mockSpace, post, refuse } from './mock-space.ts'
import { stayAwake } from './awake.ts'

stayAwake()

const ME = 'did:plc:meaaaaaaaaaaaaaaaaaaaaaa'
const OTHER = 'did:plc:otheraaaaaaaaaaaaaaaaaaa'
const ANA = 'did:plc:anaaaaaaaaaaaaaaaaaaaaaa'
const BEN = 'did:plc:benaaaaaaaaaaaaaaaaaaaaa'

type Answer = { records: { repo: string; rkey: string; record: { text: string } }[]; more: boolean; skipped?: { repo: string; error: string }[] }
const read = (s: Spaces, did = ME, options = {}) => s.all(did, SPACE, options) as Promise<Answer>
const texts = (a: Answer) => a.records.map((r) => r.record.text)

// Two writers, one account that may read, and one read done.
async function warm() {
  const m = await mockSpace()
  m.allow(ME)
  await m.write(ANA, 'a1', post('ana one'))
  await m.write(ANA, 'a3', post('ana three'))
  await m.write(BEN, 'b1', post('ben one'))
  const s = m.spaces()
  assert.deepEqual(texts(await read(s)), ['ana one', 'ana three', 'ben one'])
  assert.equal(m.count('getRepo'), 2)
  m.reset()
  return { m, s }
}
const fresh = async (m: Awaited<ReturnType<typeof mockSpace>>, options = {}) => read(m.spaces(), ME, options)

test('a second read downloads no repo, and asks the writer list and each writer what changed', async () => {
  const { m, s } = await warm()
  const again = await read(s)
  assert.deepEqual(m.calls.map((c) => c.method).filter((c) => c !== 'listWriters'), ['listRepoOps', 'listRepoOps'])
  assert.ok(m.count('listWriters') >= 1)
  assert.deepEqual(again, await fresh(m))
})

test('a new, an edited and a deleted record are read as a full download reads them, in its order', async () => {
  const { m, s } = await warm()
  await m.write(ANA, 'a2', post('ana two'))
  await m.write(ANA, 'a3', post('ana three, edited'))
  await m.write(BEN, 'b1', null)
  await m.write(BEN, 'b0', { $type: 'town.delve.feed.post', text: 7 } as never)
  const got = await read(s)
  assert.equal(m.count('getRepo'), 0)
  assert.deepEqual(texts(got).slice(0, 3), ['ana one', 'ana two', 'ana three, edited'])
  assert.deepEqual(got, await fresh(m), 'an invalid record and its error too')
})

// The PDS's notice to the space's host can fail or be refused, so the writer
// list may still show the old revision (kept.ts).
test("a post deleted without the space's host hearing of it isn't returned", async () => {
  const { m, s } = await warm()
  await m.write(ANA, 'a1', null, { told: false })
  assert.deepEqual(texts(await read(s)), ['ana three', 'ben one'])
  assert.equal(m.count('getRepo'), 0)
})

test("records cleared outside the host's log are found by the commit, and the repo is downloaded and kept again", async () => {
  const { m, s } = await warm()
  m.clear(ANA)
  await m.write(ANA, 'a9', post('after'))
  assert.deepEqual(texts(await read(s)).sort(), ['after', 'ben one'])
  assert.equal(m.count('getRepo', ANA), 1)
  await read(s)
  assert.equal(m.count('getRepo', ANA), 1)
})

test('an account that loses access reads nothing, what was kept for it goes, and reading again starts over', async () => {
  const { m, s } = await warm()
  assert.equal(s.kept.size, 2)
  m.revoke(ME)
  await assert.rejects(read(s), (e: { error?: string }) => e.error === 'SpaceNotFound')
  assert.equal(s.kept.size, 0)
  assert.equal(s.kept.bytes, 0)
  assert.equal(m.count('listRepoOps') + m.count('getRepo'), 0)
  m.allow(ME)
  assert.equal(texts(await read(s)).length, 3)
  assert.equal(m.count('getRepo'), 2)
})

test('a refusal of the writer list drops what is kept; no answer fails the read and drops nothing', async () => {
  const { m, s } = await warm()
  m.fault(GROUP, (method) => (method === 'listWriters' ? refuse('Unavailable', 503)() : undefined))
  await assert.rejects(read(s))
  assert.equal(s.kept.size, 2)
  m.fault(GROUP, (method) => (method === 'listWriters' ? refuse('Forbidden', 403)() : undefined))
  await assert.rejects(read(s), (e: { error?: string }) => e.error === 'Forbidden')
  assert.equal(s.kept.size, 0)
})

test("a removed writer's records aren't returned, nor kept", async () => {
  const { m, s } = await warm()
  m.removeWriter(ANA)
  assert.deepEqual(texts(await read(s)), ['ben one'])
  assert.equal(s.kept.size, 1)
  assert.equal(m.count('listRepoOps', ANA), 0)
})

for (const error of ['RepoDeactivated', 'RepoTakendown', 'RepoSuspended', 'RepoNotFound']) {
  test(`a writer whose host answers ${error} is left out and dropped, in both kinds of read`, async () => {
    for (const options of [{}, { untrusted: true }]) {
      const { m, s } = await warm()
      m.fault(ANA, refuse(error))
      const got = await read(s, ME, options)
      assert.deepEqual(texts(got), ['ben one'])
      assert.deepEqual(got.skipped ?? [], [])
      assert.equal(s.kept.size, 1)
      m.fault(ANA)
      m.reset()
      assert.equal(texts(await read(s, ME, options)).length, 3)
      assert.equal(m.count('getRepo', ANA), 1, 'downloaded again, nothing from before')
    }
  })
}

test("a writer's host that fails or stalls does what a first read does: fails the read, or is skipped in an inbox", async () => {
  const down = () => { throw new TypeError('fetch failed') }
  const stall = (_: string, req: Request) => new Promise<never>((_, no) => req.signal.addEventListener('abort', () => no(req.signal.reason)))
  for (const fault of [down, refuse('InternalServerError', 500)]) {
    const { m, s } = await warm()
    m.fault(ANA, fault)
    const [a, b] = await Promise.all([read(s), fresh(m)].map((p) => p.then(() => 'read', (e: Error) => `${e.name}: ${e.message}`)))
    assert.notEqual(a, 'read')
    assert.equal(a, b)
    const inbox = await read(s, ME, { untrusted: true })
    assert.deepEqual(texts(inbox), ['ben one'])
    assert.deepEqual(inbox.skipped?.map((k) => k.repo), [ANA])
  }
  const { m, s } = await warm()
  m.fault(ANA, stall)
  const inbox = await read(s, ME, { untrusted: true, timeoutMs: 300 })
  assert.deepEqual(texts(inbox), ['ben one'])
  assert.deepEqual(inbox.skipped?.map((k) => k.repo), [ANA])
  assert.deepEqual(inbox, await fresh(m, { untrusted: true, timeoutMs: 300 }))
})

// A group read has no deadline of its own, before or after this: it waits as
// long as the connection does.
test("a writer's host that stalls in a group read: asked for changes it is given up on and the repo downloaded; stalled altogether, the read waits and then fails, never answered from memory", async () => {
  const { m, s } = await warm()
  ;(s.kept as { limits: typeof KEPT }).limits = { ...KEPT, syncMs: 100 }
  await m.write(ANA, 'a1', null)
  const stalled = (req: Request) => new Promise<never>((_, no) => req.signal.addEventListener('abort', () => no(req.signal.reason)))
  m.fault(ANA, (method, req) => (method === 'listRepoOps' ? stalled(req) : undefined))
  assert.deepEqual(texts(await read(s)).sort(), ['ana three', 'ben one'])
  assert.equal(m.count('getRepo', ANA), 1)

  const again = await warm()
  ;(again.s.kept as { limits: typeof KEPT }).limits = { ...KEPT, syncMs: 100 }
  let cut = () => {}
  const connection = new Promise<never>((_, no) => (cut = () => no(new TypeError('fetch failed'))))
  again.m.fault(ANA, (method, req) => (method === 'listRepoOps' ? stalled(req) : connection))
  let settled = false
  const reading = read(again.s).finally(() => (settled = true))
  reading.catch(() => {})
  while (!again.m.count('getRepo', ANA)) await new Promise((r) => setTimeout(r, 5))
  await new Promise((r) => setTimeout(r, 200))
  assert.equal(settled, false)
  cut()
  await assert.rejects(reading)
  again.m.fault(ANA)
  assert.equal(texts(await read(again.s)).length, 3)
})

test('a failed first download keeps nothing, and the next read downloads it whole', async () => {
  const m = await mockSpace()
  m.allow(ME)
  await m.write(ANA, 'a1', post('ana one'))
  const s = m.spaces()
  m.fault(ANA, (method) => (method === 'getRepo' ? new Response('cut short', { status: 200, headers: { 'content-type': 'application/vnd.dasl.star' } }) : undefined))
  await assert.rejects(read(s))
  assert.equal(s.kept.size, 0)
  m.fault(ANA)
  assert.deepEqual(texts(await read(s)), ['ana one'])
})

test('changes that do not match the commit are never used: the repo is downloaded and verified instead', async () => {
  const { m, s } = await warm()
  await m.write(ANA, 'a4', post('ana four'))
  let forged = 0
  m.fault(ANA, async (method, req) => {
    if (method !== 'listRepoOps' || forged++) return undefined
    const real = await m.honest(req)
    const body = JSON.parse((await real.text()).replace('ana four', 'forged'))
    return new Response(JSON.stringify(body), { status: 200, headers: real.headers })
  })
  assert.deepEqual(texts(await read(s)), ['ben one', 'ana one', 'ana three', 'ana four'])
  assert.equal(forged > 0, true)
  assert.equal(m.count('getRepo', ANA), 1)
})

test("a host without listRepoOps is asked once, then read as before, with no failed request each time", async () => {
  const { m, s } = await warm()
  m.fault(ANA, (method) => (method === 'listRepoOps' ? refuse('MethodNotImplemented', 501)() : undefined))
  for (let i = 0; i < 4; i++) assert.equal(texts(await read(s)).length, 3)
  assert.equal(m.count('listRepoOps', ANA), 1)
  assert.equal(m.count('getRepo', ANA), 4)
  assert.equal(m.count('getRepo', BEN), 0)
  assert.equal(s.kept.size, 1, 'nothing kept for it')
})

test('two accounts on one space keep their own copies, and one losing access leaves the other reading', async () => {
  const { m, s } = await warm()
  m.allow(OTHER)
  await read(s, OTHER)
  assert.equal(m.count('getRepo'), 2, "the second account's first read downloads for itself")
  assert.equal(s.kept.size, 4)
  m.revoke(ME)
  await assert.rejects(read(s, ME))
  assert.equal(s.kept.size, 2)
  assert.equal(texts(await read(s, OTHER)).length, 3)
})

test('a new sign-in or a logout drops what was kept, and a read still running then keeps nothing', async () => {
  const { m, s } = await warm()
  s.forget(ME)
  assert.equal(s.kept.size, 0)
  let go = () => {}
  const held = new Promise<void>((r) => (go = r))
  m.fault(ANA, async (method) => { if (method === 'getRepo') await held; return undefined })
  const running = read(s)
  while (!m.count('getRepo', ANA)) await new Promise((r) => setTimeout(r, 5))
  s.forget(ME)
  go()
  assert.equal(texts(await running).length, 3)
  assert.equal(s.kept.size, 0)
})

test('the memory bound holds: the least recently read repo goes first, and one too large is never kept', async () => {
  const { m, s } = await warm()
  const all = s.kept
  assert.ok(all.bytes > 0 && all.bytes <= KEPT.maxBytes)
  ;(all as { limits: typeof KEPT }).limits = { ...KEPT, maxBytes: 20_000, maxRepoBytes: 8_000 }
  for (let i = 2; i < 8; i++) await m.write(`did:plc:w${i}aaaaaaaaaaaaaaaaaaaaaa`, 'r', post(`w${i}`))
  await m.write(BEN, 'b2', post('x'.repeat(9_000)))
  assert.equal(texts(await read(s)).length, 10)
  assert.ok(all.bytes <= 20_000, `${all.bytes}`)
  assert.ok(all.size >= 2 && all.size <= 4, `${all.size}`)
  m.reset()
  assert.deepEqual(await read(s), await fresh(m), 'what was dropped is downloaded, and the answer is the same')

  const kept = new KeptRepos({ ...KEPT, maxBytes: 10_000 })
  const scope = kept.scope()
  const repo = { head: { rev: 'r', state: new Uint8Array() }, records: new Map() }
  scope.put('a', repo)
  scope.put('b', repo)
  scope.get('a')
  scope.put('c', repo)
  assert.ok(scope.get('a') && scope.get('c') && !scope.get('b'))

  const roomy = new KeptRepos({ ...KEPT, maxRepoBytes: 5_000 }).scope()
  const big = { collection: 'c', rkey: 'r', cid: {} as never, bytes: new Uint8Array(5_000) }
  roomy.put('a', repo)
  roomy.put('a', { ...repo, records: new Map([['c/r', big]]) })
  assert.equal(roomy.get('a'), undefined, 'one grown too large goes, its older copy too')
  assert.equal(roomy.all.bytes, 0)
})
