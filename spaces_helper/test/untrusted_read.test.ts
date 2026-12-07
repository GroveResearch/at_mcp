import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readWriters, UNTRUSTED_READ, type WriterSource } from '../src/spaces.ts'

const invite = (group: string) => ({ $type: 'org.atgrp.invite', group, createdAt: '2026-12-07T23:00:00Z' })

// A space whose writers' hosts answer as `hosts` says: records, a thrown
// error, or never.
function space(writers: string[], hosts: Record<string, unknown>, removed: string[] = []): WriterSource & { asked: string[] } {
  const asked: string[] = []
  return {
    asked,
    async *writers() {
      for (const repo of writers) yield { $type: 'com.atproto.space.defs#repoWrite', repo }
      for (const repo of removed) yield { $type: 'com.atproto.space.defs#repoRemoved', repo }
    },
    async getRepoSnapshot({ repo, signal }) {
      asked.push(repo)
      const h = hosts[repo]
      if (h === 'stall') {
        return new Promise((_, reject) => signal?.addEventListener('abort', () => reject(signal.reason)))
      }
      if (h instanceof Error || (h && typeof h === 'object' && 'error' in (h as object))) throw h
      return { records: [{ collection: 'org.atgrp.invite', rkey: 'self', cid: 'bafy', record: h ?? invite(repo) }] }
    },
    collectionSchema(collection) {
      if (collection !== 'org.atgrp.invite') throw new TypeError('not declared')
      return { safeValidate: (v: unknown) => ({ success: true, value: v }) }
    },
  }
}

test("a writer whose host refuses is skipped and named; the others' invites are read", async () => {
  const refusal = Object.assign(new Error('nope'), { error: 'InvalidRequest', status: 400 })
  const s = space(['did:plc:group', 'did:plc:spam'], { 'did:plc:spam': refusal })
  const r = await readWriters(s, { hostOf: async (repo) => (repo === 'did:plc:spam' ? 'https://elsewhere.example' : undefined) })
  assert.deepEqual(r.records.map((x) => x.repo), ['did:plc:group'])
  assert.equal(r.records[0].valid, true)
  assert.deepEqual(r.skipped, [{ repo: 'did:plc:spam', host: 'https://elsewhere.example', error: '400 InvalidRequest' }])
  assert.equal(r.unread, 0)
  assert.equal(r.writers, 2)
})

test('a network failure or a repo that does not verify is skipped too; a gone repo is not reported', async () => {
  const s = space(['did:plc:a', 'did:plc:b', 'did:plc:c', 'did:plc:ok'], {
    'did:plc:a': new TypeError('fetch failed'),
    'did:plc:b': Object.assign(new Error('bad mac'), { name: 'SpaceRepoVerificationError' }),
    'did:plc:c': Object.assign(new Error('gone'), { error: 'RepoNotFound', status: 400 }),
  })
  const r = await readWriters(s)
  assert.deepEqual(r.records.map((x) => x.repo), ['did:plc:ok'])
  assert.deepEqual(r.skipped.map((k) => k.repo).sort(), ['did:plc:a', 'did:plc:b'])
})

test('a host that stalls costs at most the per-writer wait, and is skipped', async () => {
  const s = space(['did:plc:slow', 'did:plc:ok'], { 'did:plc:slow': 'stall' })
  const t = Date.now()
  const r = await readWriters(s, { perWriterMs: 200 })
  assert.ok(Date.now() - t < 2000)
  assert.deepEqual(r.records.map((x) => x.repo), ['did:plc:ok'])
  assert.deepEqual(r.skipped.map((k) => [k.repo, k.error]), [['did:plc:slow', 'no answer in time']])
})

test('a flood: at most maxWriters are fetched, the newest first, and the rest counted as unread', async () => {
  const writers = Array.from({ length: 120 }, (_, i) => `did:plc:w${i}`)
  const s = space(writers, {})
  const r = await readWriters(s)
  assert.equal(UNTRUSTED_READ.maxWriters, 50)
  assert.equal(s.asked.length, 50)
  assert.ok(s.asked.includes('did:plc:w119'), 'the newest writer is read')
  assert.ok(!s.asked.includes('did:plc:w0'), 'the oldest past the cap is not')
  assert.equal(r.unread, 70)
  assert.equal(r.writers, 120)
})

test('the whole read stops at its deadline; what is left is unread, not an error', async () => {
  const writers = Array.from({ length: 12 }, (_, i) => `did:plc:s${i}`)
  const hosts = Object.fromEntries(writers.map((w) => [w, 'stall']))
  const t = Date.now()
  const r = await readWriters(space(writers, hosts), { timeoutMs: 300, perWriterMs: 10_000, concurrency: 4 })
  assert.ok(Date.now() - t < 2000)
  assert.equal(r.skipped.length + r.unread, 12)
  assert.ok(r.unread >= 8)
})

test('removed writers are not read; a record of another type than its collection is invalid', async () => {
  const s = space(['did:plc:odd'], { 'did:plc:odd': { $type: 'org.atgrp.other', x: 1 } }, ['did:plc:left'])
  const r = await readWriters(s)
  assert.deepEqual(s.asked, ['did:plc:odd'])
  assert.equal(r.records[0].valid, false)
})

// muse's inbox, 2026-12-07: a writer with no identity at the PLC directory
// ("DID not available", a 404 from the directory) failed the whole read.
test('a writer whose DID does not resolve, or names no PDS, is skipped and named; the rest are read', async () => {
  const { DidError } = await import('@atproto/did')
  const ghost = 'did:plc:opp4fhp5voqxh5zexqf7yjzt'
  const s = space(['did:plc:group', ghost, 'did:plc:nopds'], {
    [ghost]: new DidError(ghost, 'DID not available', 'did-fetch-error', 404),
    'did:plc:nopds': new TypeError('No PDS found in DID document'),
  })
  const r = await readWriters(s, {
    hostOf: async (repo) => {
      if (repo === ghost) throw new DidError(ghost, 'DID not available', 'did-fetch-error', 404)
      return undefined
    },
  })
  assert.deepEqual(r.records.map((x) => x.repo), ['did:plc:group'])
  const byRepo = Object.fromEntries(r.skipped.map((k) => [k.repo, k]))
  assert.equal(byRepo[ghost].host, undefined)
  assert.match(byRepo[ghost].error, /its DID didn't resolve \(did-fetch-error 404: DID not available\)/)
  assert.match(byRepo['did:plc:nopds'].error, /No PDS found/)
  assert.equal(r.skipped.length, 2)
})

test("what a writer's host says is kept to one bounded line before it is logged", async () => {
  const loud = Object.assign(new Error('x'), { error: 'Bad\nfake log line\r\n' + 'A'.repeat(500), status: 400 })
  const r = await readWriters(space(['did:web:evil.example'], { 'did:web:evil.example': loud }), {
    hostOf: async () => 'https://evil.example\nINJECTED',
  })
  const [k] = r.skipped
  assert.ok(!/[\n\r]/.test(k.error) && !/[\n\r]/.test(k.host ?? ''))
  assert.ok(k.error.length <= 200)
})
