import { test } from 'node:test'
import assert from 'node:assert/strict'
import { mkdtemp, writeFile, readdir, readFile, utimes } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { fork } from 'node:child_process'
import { lockFileName, takeOver, withFileLock } from '../src/lock.ts'
import { townPost } from '../src/types.ts'
import { generateKey, keyProof, loadKey } from '../src/keys.ts'
import { decodeJwt, decodeProtectedHeader, importJWK, jwtVerify } from 'jose'

test('two holders of one lock never overlap, across processes too', async () => {
  const dir = await mkdtemp(join(tmpdir(), 'lock-'))
  const log = join(dir, 'log')
  // A second process takes the same lock while this one holds it.
  const child = `
    const { withFileLock } = await import(${JSON.stringify(new URL('../src/lock.ts', import.meta.url).href)})
    const { appendFile } = await import('node:fs/promises')
    await withFileLock(${JSON.stringify(dir)}, 'refresh', async () => {
      await appendFile(${JSON.stringify(log)}, 'child-in\\n')
      await new Promise((r) => setTimeout(r, 100))
      await appendFile(${JSON.stringify(log)}, 'child-out\\n')
    })`
  const script = join(dir, 'child.mjs')
  await writeFile(script, child)
  const { appendFile, readFile } = await import('node:fs/promises')
  const mine = withFileLock(dir, 'refresh', async () => {
    await appendFile(log, 'parent-in\n')
    const p = fork(script, { execArgv: ['--experimental-transform-types', '--no-warnings'] })
    await new Promise((r) => setTimeout(r, 300))
    await appendFile(log, 'parent-out\n')
    return p
  })
  const p = await mine
  await new Promise((r) => p.on('exit', r))
  assert.deepEqual((await readFile(log, 'utf8')).trim().split('\n'), ['parent-in', 'parent-out', 'child-in', 'child-out'])
  assert.deepEqual((await readdir(dir)).filter((f) => f.endsWith('.lock')), [])
})

test('a lock left by a process that died is taken over', async () => {
  const dir = await mkdtemp(join(tmpdir(), 'lock-'))
  const name = 'oauth:x'
  const file = join(dir, lockFileName(name))
  await writeFile(file, JSON.stringify({ pid: 2 ** 22 + 12345, at: Date.now() }))
  assert.equal(await withFileLock(dir, name, async () => 'taken'), 'taken')
})

test('a lock file left empty, by a holder killed as it took it, is taken over', async () => {
  const dir = await mkdtemp(join(tmpdir(), 'lock-'))
  const name = 'store:oauth-sessions.json'
  const file = join(dir, lockFileName(name))
  await writeFile(file, '')
  // Fresh, it may still be being written: waited for, not taken.
  const early = await Promise.race([
    withFileLock(dir, name, async () => 'taken'),
    new Promise((r) => setTimeout(() => r('waiting'), 500)),
  ])
  assert.equal(early, 'waiting')
  // Once it has stayed unreadable, it is taken over.
  const old = new Date(Date.now() - 10_000)
  await utimes(file, old, old)
  assert.equal(await withFileLock(dir, name, async () => 'taken'), 'taken')
})

test("a lock is never seen half written, and a dead holder's draft is cleared", async () => {
  const dir = await mkdtemp(join(tmpdir(), 'lock-'))
  const name = 'oauth:y'
  const dead = 2 ** 22 + 54321
  await writeFile(join(dir, `${lockFileName(name)}.${dead}.0badc0de.draft`), '')
  const seen = await withFileLock(dir, name, async () => JSON.parse(await readFile(join(dir, lockFileName(name)), 'utf8')))
  assert.equal(seen.pid, process.pid)
  assert.deepEqual(await readdir(dir), [])
})

test('a key proof is the login key signing one call by one caller about one agent', async () => {
  const dir = await mkdtemp(join(tmpdir(), 'proof-'))
  const keyFile = join(dir, 'k.json')
  const pub = await generateKey(keyFile)
  const key = await loadKey(keyFile)
  const proof = await keyProof(key, { iss: 'did:plc:principal', sub: 'agent.test', aud: 'did:web:pds.test', lxm: 'town.delve.agent.createAgent' })
  const header = decodeProtectedHeader(proof)
  assert.deepEqual(header, { typ: 'agent-key-proof+jwt', alg: 'ES256' })
  const payload = decodeJwt(proof)
  assert.equal(payload.iss, 'did:plc:principal')
  assert.equal(payload.sub, 'agent.test')
  assert.equal(payload.aud, 'did:web:pds.test')
  assert.equal(payload.lxm, 'town.delve.agent.createAgent')
  assert.ok(payload.jti && payload.iat)
  await jwtVerify(proof, await importJWK(key.jwk, 'ES256'))
  assert.match(pub.didKey, /^did:key:zDn/)
})

test("a space post's text is held to town.delve.feed.post's limits, not app.bsky's", () => {
  const post = (text: string) => ({ $type: 'town.delve.feed.post', text, createdAt: '2026-11-27T00:00:00.000Z' })
  assert.equal(townPost.safeParse(post('a'.repeat(301))).success, true)
  assert.equal(townPost.safeParse(post('a'.repeat(100000))).success, true)
  assert.equal(townPost.safeParse(post('a'.repeat(100001))).success, false)
})

// #476: a machine paused between runs jumps its wall clock forward by the
// whole pause on resume, so every lock held across the pause looks old.
test("a live owner's lock that looks old by the wall clock (a paused machine) is not taken while its owner keeps it fresh", async () => {
  const dir = await mkdtemp(join(tmpdir(), 'lock-'))
  const name = 'oauth:@atproto-oauth-client-did:plc:x'
  const file = join(dir, lockFileName(name))
  // Held by this live process, last touched ten minutes ago by the clock.
  await writeFile(file, JSON.stringify({ pid: process.pid, token: 'owner', at: Date.now() - 600_000 }))
  const old = new Date(Date.now() - 600_000)
  await utimes(file, old, old)
  // Its owner wakes and touches it, as its heartbeat does.
  const beat = setInterval(() => {
    const now = new Date()
    void utimes(file, now, now).catch(() => {})
  }, 20)
  try {
    await assert.rejects(
      withFileLock(dir, name, async () => 'taken', { staleMs: 1_000, heartbeatMs: 20, quietMs: 100, waitMs: 600 }),
      (err: Error) => err.name === 'LockTimeout',
    )
  } finally {
    clearInterval(beat)
  }
  // Nothing removed the owner's lock.
  assert.equal(JSON.parse(await readFile(file, 'utf8')).token, 'owner')
})

test('a live owner paused for 70 s keeps its lock: no takeover before STALE_MS (10 minutes), whatever a waiter watches', async () => {
  const dir = await mkdtemp(join(tmpdir(), 'lock-'))
  const name = 'oauth:paused'
  const file = join(dir, lockFileName(name))
  // Held by this live process, untouched for 70 s: its owner is paused.
  await writeFile(file, JSON.stringify({ pid: process.pid, token: 'paused', at: Date.now() - 70_000 }))
  const then = new Date(Date.now() - 70_000)
  await utimes(file, then, then)
  // The default STALE_MS; a short quiet watch and wait, so the test is quick.
  await assert.rejects(
    withFileLock(dir, name, async () => 'taken', { heartbeatMs: 20, quietMs: 100, waitMs: 600 }),
    (err: Error) => err.name === 'LockTimeout',
  )
  assert.equal(JSON.parse(await readFile(file, 'utf8')).token, 'paused')
})

test("a live pid's lock nobody touches (a pid reused after its owner died) is taken over once it has stayed quiet", async () => {
  const dir = await mkdtemp(join(tmpdir(), 'lock-'))
  const name = 'oauth:z'
  const file = join(dir, lockFileName(name))
  await writeFile(file, JSON.stringify({ pid: process.pid, token: 'gone', at: Date.now() - 600_000 }))
  const old = new Date(Date.now() - 600_000)
  await utimes(file, old, old)
  const started = performance.now()
  const got = await withFileLock(dir, name, async () => 'taken', { staleMs: 1_000, heartbeatMs: 20, quietMs: 200, waitMs: 5_000 })
  assert.equal(got, 'taken')
  // Not at once on the wall clock's say-so: only after watching it quiet.
  assert.ok(performance.now() - started >= 200)
})

test('a holder keeps its lock fresh while it works, and removes only its own', async () => {
  const dir = await mkdtemp(join(tmpdir(), 'lock-'))
  const name = 'oauth:w'
  const file = join(dir, lockFileName(name))
  const { stat } = await import('node:fs/promises')
  await withFileLock(
    dir,
    name,
    async () => {
      const first = (await stat(file)).mtimeMs
      await new Promise((r) => setTimeout(r, 150))
      assert.ok((await stat(file)).mtimeMs > first, 'touched while held')
      // Taken over from under it (judged gone): the new owner's file stays.
      await writeFile(file, JSON.stringify({ pid: process.pid, token: 'thief', at: Date.now() }))
    },
    { heartbeatMs: 20 },
  )
  assert.equal(JSON.parse(await readFile(file, 'utf8')).token, 'thief')
})

test('a takeover removes only the lock it judged stale, never one a new holder linked since', async () => {
  const dir = await mkdtemp(join(tmpdir(), 'lock-'))
  const file = join(dir, lockFileName('oauth:r'))
  const stale = JSON.stringify({ pid: 2 ** 22 + 1, token: 'dead', at: 0 })
  // Another waiter took it over first, and its new holder linked its lock.
  const fresh = JSON.stringify({ pid: process.pid, token: 'new-holder', at: Date.now() })
  await writeFile(file, fresh)
  await takeOver(file, stale)
  assert.equal(await readFile(file, 'utf8'), fresh)
  assert.deepEqual((await readdir(dir)).sort(), [lockFileName('oauth:r')])
  // The lock it judged is removed.
  await writeFile(file, stale)
  await takeOver(file, stale)
  assert.deepEqual(await readdir(dir), [])
})
