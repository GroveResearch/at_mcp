// A group's space read member by member (`readMembers`, #550).
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { XrpcResponseError } from '@atproto/lex-client'
import { refused } from '../src/errors.ts'
import { readMembers, type WriterSource } from '../src/spaces.ts'

const gone = (error: string) =>
  new XrpcResponseError({ nsid: 'com.atproto.space.getRepo' } as never, new Response(null, { status: 400 }), {
    encoding: 'application/json',
    body: { error, message: error },
  } as never)

const post = (rkey: string, collection = 'x.post') => ({ collection, rkey, cid: 'bafy', record: { $type: collection } })

function group(hosts: Record<string, unknown>): WriterSource & { asked: string[] } {
  const asked: string[] = []
  return {
    asked,
    async *writers() {
      for (const repo of Object.keys(hosts)) yield { $type: 'com.atproto.space.defs#repoWrite', repo }
    },
    async getRepoSnapshot({ repo, signal }) {
      asked.push(repo)
      const h = hosts[repo]
      if (h === 'stall') return new Promise((_, reject) => signal?.addEventListener('abort', () => reject(signal.reason)))
      if (h instanceof Error) throw h
      return { records: h as ReturnType<typeof post>[] }
    },
    collectionSchema(collection) {
      if (collection !== 'x.post') throw new TypeError('not declared')
      return { safeValidate: (v: unknown) => ({ success: true, value: v }) }
    },
  }
}

test("a member whose server is refused, down or stalled is named, and every other member's records are read whole and in order", async () => {
  const s = group({
    'did:a': [post('1'), post('2'), post('odd', 'y.other')],
    'did:fake-ip': new TypeError('fetch failed', { cause: refused('host_refused', 'no', { host: 'pds.b' }) }),
    'did:down': new TypeError('fetch failed'),
    'did:stall': 'stall',
    'did:left': gone('RepoDeactivated'),
    'did:z': [post('3')],
  })
  const r = await readMembers(s, { perWriterMs: 100, hostOf: async (repo) => `https://${repo.slice(4)}.example` })
  assert.deepEqual(r.records.map((x) => [x.repo, x.rkey, x.valid]), [['did:a', '1', true], ['did:a', '2', true], ['did:a', 'odd', false], ['did:z', '3', true]])
  assert.deepEqual(r.skipped.map((x) => [x.repo, x.host]), [['did:fake-ip', 'https://fake-ip.example'], ['did:down', 'https://down.example'], ['did:stall', 'https://stall.example']])
  assert.match(r.skipped[0].error, /^host_refused/)
  assert.equal(r.skipped[2].error, 'no answer in time')
})

test("the group's own repo holds its takedowns: read first, and the read fails without it", async () => {
  const down = new TypeError('the group is down')
  const s = group({ 'did:a': [post('1')], 'did:group': down })
  await assert.rejects(readMembers(s, { owner: 'did:group' }), down)
  assert.equal(s.asked[0], 'did:group')
  // A group that never wrote in its space has nothing to miss.
  assert.equal((await readMembers(group({ 'did:a': [post('1')] }), { owner: 'did:group' })).records.length, 1)
})

test('when no member at all can be read, the read fails rather than answer an empty group', async () => {
  const down = new TypeError('offline')
  await assert.rejects(readMembers(group({ 'did:a': down, 'did:b': new TypeError('offline too') })), down)
  assert.deepEqual(await readMembers(group({ 'did:a': gone('RepoNotFound') })), { records: [], skipped: [] })
  assert.deepEqual(await readMembers(group({})), { records: [], skipped: [] })
})

test('many stalled members hold a read no longer than its whole time', async () => {
  const hosts: Record<string, unknown> = { 'did:ok': [post('1')] }
  for (let i = 0; i < 40; i++) hosts[`did:s${i}`] = 'stall'
  const started = Date.now()
  const r = await readMembers(group(hosts), { perWriterMs: 200, timeoutMs: 500 })
  assert.ok(Date.now() - started < 1500)
  assert.equal(r.records.length, 1)
  assert.equal(r.skipped.length, 40)
})
