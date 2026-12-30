import { test } from 'node:test'
import assert from 'node:assert/strict'
import { XrpcResponseError } from '@atproto/lex-client'
import { readWriters, UNTRUSTED_READ, type WriterSource } from '../src/spaces.ts'
import { stayAwake } from './awake.ts'

stayAwake()

// An XRPC error answer from a writer's host, as lex-client throws it.
const xrpcError = (status: number, error: string) =>
  new XrpcResponseError({ nsid: 'com.atproto.space.getRepo' } as never, new Response(null, { status }), {
    encoding: 'application/json',
    body: { error, message: error },
  } as never)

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
  const refusal = xrpcError(400, 'InvalidRequest')
  const s = space(['did:plc:group', 'did:plc:spam'], { 'did:plc:spam': refusal })
  const r = await readWriters(s, { hostOf: async (repo) => (repo === 'did:plc:spam' ? 'https://elsewhere.example' : undefined) })
  assert.deepEqual(r.records.map((x) => x.repo), ['did:plc:group'])
  assert.equal(r.records[0].valid, true)
  assert.deepEqual(r.skipped, [{ repo: 'did:plc:spam', host: 'https://elsewhere.example', error: '400 InvalidRequest' }])
  assert.equal(r.unread, 0)
  assert.equal(r.writers, 2)
})

test('a network failure or a repo that does not verify is skipped too; a gone repo is not reported', async () => {
  const s = space(['did:plc:a', 'did:plc:b', 'did:plc:c', 'did:plc:d', 'did:plc:ok'], {
    'did:plc:a': new TypeError('fetch failed'),
    'did:plc:b': Object.assign(new Error('bad mac'), { name: 'SpaceRepoVerificationError' }),
    'did:plc:c': xrpcError(400, 'RepoNotFound'),
    // Gone-looking, but not an XRPC answer: skipped and reported, not ignored.
    'did:plc:d': Object.assign(new Error('fake'), { error: 'RepoNotFound' }),
  })
  const r = await readWriters(s)
  assert.deepEqual(r.records.map((x) => x.repo), ['did:plc:ok'])
  assert.deepEqual(r.skipped.map((k) => k.repo).sort(), ['did:plc:a', 'did:plc:b', 'did:plc:d'])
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

test('removed writers are not read; a record of another type than its collection is dropped', async () => {
  const s = space(['did:plc:odd'], { 'did:plc:odd': { $type: 'org.atgrp.other', x: 1 } }, ['did:plc:left'])
  const r = await readWriters(s)
  assert.deepEqual(s.asked, ['did:plc:odd'])
  assert.deepEqual(r.records, [])
})

// Security and code review of #508: the newest writers are read first, so one
// writer serving hundreds of records must not fill the limit and hide a real
// group's invite.
test("a newest writer serving 600 records can't push a real group's invite out", async () => {
  const many = (n: number, valid: boolean) =>
    Array.from({ length: n }, (_, i) => ({ collection: 'org.atgrp.invite', rkey: `r${i}`, cid: 'bafy', record: valid ? invite('did:plc:spam') : { $type: 'org.atgrp.other' } }))
  const asked: string[] = []
  const s: WriterSource = {
    async *writers() {
      yield { $type: 'com.atproto.space.defs#repoWrite', repo: 'did:plc:group' }
      yield { $type: 'com.atproto.space.defs#repoWrite', repo: 'did:plc:junk' }
      yield { $type: 'com.atproto.space.defs#repoWrite', repo: 'did:plc:spam' }
    },
    async getRepoSnapshot({ repo }) {
      asked.push(repo)
      if (repo === 'did:plc:spam') return { records: many(600, true) }
      if (repo === 'did:plc:junk') return { records: many(600, false) }
      return { records: [{ collection: 'org.atgrp.invite', rkey: 'g', cid: 'bafy', record: invite('did:plc:group') }] }
    },
    collectionSchema: (c) => {
      if (c !== 'org.atgrp.invite') throw new TypeError('no')
      return { safeValidate: (v: unknown) => ({ success: true, value: v }) }
    },
  }
  const r = await readWriters(s, { limit: 500 })
  assert.ok(r.records.some((x) => x.repo === 'did:plc:group'), "the group's invite is read")
  assert.equal(r.records.filter((x) => x.repo === 'did:plc:spam').length, UNTRUSTED_READ.perWriter)
  assert.equal(r.records.filter((x) => x.repo === 'did:plc:junk').length, 0, 'invalid records are dropped')
  assert.equal(r.capped, 1, 'the writer with more is counted')
})

test('a writer listed again was updated: it counts as newest, and is read once', async () => {
  const writers = Array.from({ length: 60 }, (_, i) => `did:plc:w${i}`)
  const s = space([...writers, 'did:plc:w0'], {})
  await readWriters(s)
  assert.ok(s.asked.includes('did:plc:w0'), 'w0, written again last, is among the 50 newest')
  assert.equal(s.asked.filter((x) => x === 'did:plc:w0').length, 1)
  assert.ok(!s.asked.includes('did:plc:w10'))
})

test("a skipped writer's host lookup is held to its own wait, and none for a DID that didn't resolve", async () => {
  const { DidError } = await import('@atproto/did')
  const s = space(['did:web:stall.example', 'did:web:gone.example'], {
    'did:web:stall.example': Object.assign(new Error('x'), { error: 'InvalidRequest', status: 400 }),
    'did:web:gone.example': new DidError('did:web:gone.example', 'nope', 'did-fetch-error', 404),
  })
  const looked: string[] = []
  const t = Date.now()
  const r = await readWriters(s, {
    hostLookupMs: 100,
    hostOf: (repo) => {
      looked.push(repo)
      return new Promise(() => {})
    },
  })
  assert.ok(Date.now() - t < 1500)
  assert.deepEqual(looked, ['did:web:stall.example'])
  assert.equal(r.skipped.length, 2)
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
  const loud = Object.assign(new Error('x'), { error: 'Bad\nfake\u2028log\u202eline\u0085\r\n' + 'A'.repeat(500), status: 400 })
  const r = await readWriters(space(['did:web:evil.example'], { 'did:web:evil.example': loud }), {
    hostOf: async () => 'https://evil.example\nINJECTED',
  })
  const [k] = r.skipped
  assert.ok(!/[\n\r\u2028\u202e\u0085]/.test(k.error) && !/[\n\r]/.test(k.host ?? ''))
  assert.ok(k.error.length <= 200)
})

// Code review of #508: the account's own records in its agent inbox (its
// declines and codes) are never capped or crowded out by strangers.
test("the space's owner is read first and whole, whatever writes after it", async () => {
  const owner = 'did:plc:owner'
  const strangers = Array.from({ length: 60 }, (_, i) => `did:plc:s${i}`)
  const ownRecords = Array.from({ length: 8 }, (_, i) => ({ collection: 'org.atgrp.invite', rkey: `own${i}`, cid: 'bafy', record: invite(owner) }))
  const asked: string[] = []
  const s: WriterSource = {
    async *writers() {
      yield { $type: 'com.atproto.space.defs#repoWrite', repo: owner }
      for (const repo of strangers) yield { $type: 'com.atproto.space.defs#repoWrite', repo }
    },
    async getRepoSnapshot({ repo }) {
      asked.push(repo)
      if (repo === owner) return { records: ownRecords }
      return { records: [{ collection: 'org.atgrp.invite', rkey: 'x', cid: 'bafy', record: invite(repo) }] }
    },
    collectionSchema: () => ({ safeValidate: (v: unknown) => ({ success: true, value: v }) }),
  }
  const r = await readWriters(s, { owner })
  assert.equal(asked[0], owner)
  assert.equal(r.records.filter((x) => x.repo === owner).length, 8, 'every own record, past the per-writer cap')
  assert.equal(asked.length, 51, 'the owner plus the 50 newest strangers')
  assert.equal(r.unread, 10)
  assert.equal(r.capped, 0)
})

test("a writer's newest records are the ones kept", async () => {
  const recs = Array.from({ length: 8 }, (_, i) => ({ collection: 'org.atgrp.invite', rkey: `r${i}`, cid: 'bafy', record: { ...invite('did:plc:g'), createdAt: `2026-12-0${i + 1}T00:00:00Z` } }))
  const s: WriterSource = {
    async *writers() { yield { $type: 'com.atproto.space.defs#repoWrite', repo: 'did:plc:g' } },
    async getRepoSnapshot() { return { records: recs } },
    collectionSchema: () => ({ safeValidate: (v: unknown) => ({ success: true, value: v }) }),
  }
  const r = await readWriters(s)
  assert.deepEqual(r.records.map((x) => x.rkey), ['r7', 'r6', 'r5', 'r4', 'r3'])
  assert.equal(r.capped, 1)
})

test("a failure reading the owner's own repo fails the read; a stranger's doesn't", async () => {
  const owner = 'did:plc:owner'
  const s = space([owner, 'did:plc:other'], { [owner]: xrpcError(500, 'InternalServerError'), 'did:plc:other': xrpcError(400, 'InvalidRequest') })
  await assert.rejects(readWriters(s, { owner }), (e: unknown) => (e as { error?: string }).error === 'InternalServerError')
  const ok = await readWriters(space([owner, 'did:plc:other'], { 'did:plc:other': xrpcError(400, 'InvalidRequest') }), { owner })
  assert.equal(ok.skipped.length, 1)
})

// Security review, 2026-12-24: whoever writes last into an open inbox is read
// first, so 60 strangers must not keep an agent the account endorsed unread.
test('the writers the account knows are read before strangers, outside their cap', async () => {
  const strangers = Array.from({ length: 60 }, (_, i) => `did:plc:s${i}`)
  const s = space(['did:plc:known', ...strangers], {})
  const r = await readWriters(s, { first: ['did:plc:known', 'did:plc:notthere'] })
  assert.equal(s.asked[0], 'did:plc:known')
  assert.equal(r.records[0].repo, 'did:plc:known')
  assert.equal(r.records.length, 1 + UNTRUSTED_READ.maxWriters)
  assert.equal(r.unread, 10)
  assert.equal(r.firstUnread, 0)
})

test('writers the account knows that the time ran out for are counted', async () => {
  const known = Array.from({ length: 6 }, (_, i) => `did:plc:k${i}`)
  const s = space(known, Object.fromEntries(known.map((k) => [k, 'stall'])))
  const r = await readWriters(s, { first: known, timeoutMs: 100, perWriterMs: 10_000, concurrency: 4 })
  assert.equal(r.firstUnread, 2)
  assert.equal(r.skipped.length, 4)
})

test("known writers whose records the read's limit cuts off are counted; strangers aren't", async () => {
  const known = Array.from({ length: 6 }, (_, i) => `did:plc:k${i}`)
  const s = space([...known, 'did:plc:stranger'], {})
  const cut = await readWriters(s, { first: known, limit: 4 })
  assert.equal(cut.records.length, 4)
  assert.equal(cut.firstUnread, 2)
  const whole = await readWriters(s, { first: known, limit: 6 })
  assert.equal(whole.firstUnread, 0, 'only the stranger was cut')
  assert.equal(whole.truncated, true)
})
