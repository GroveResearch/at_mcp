// #476: a refresh whose answer never arrives. On a box that is paused
// between runs, behind an egress proxy, a refresh can reach the PDS (which
// rotates the token) while its answer is lost, or fail before it reaches the
// PDS at all. Neither may be said as a lost session, nor end it here; a
// token the server really did spend ends the session at the next refresh,
// and that is said, with why.
import { test, before, after } from 'node:test'
import assert from 'node:assert/strict'
import { mkdtemp, readFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { Helper } from '../src/main.ts'
import { SignInBudget } from '../src/signin_budget.ts'
import { startMockPds, type MockPds } from './mock-pds.ts'

const SCOPE = 'atproto transition:generic'

let pds: MockPds
let dir: string
let helper: Helper
const logs: { level: string; message: string; meta?: Record<string, unknown> }[] = []
// How the next token request fails: `after`, the PDS answers it and the
// answer is lost (a reset, as a proxy whose connection didn't survive a
// pause); `before`, it never reaches the PDS.
// `body`, the PDS answers, and the connection is cut while its body is read.
let lose: 'after' | 'before' | 'body' | null = null

const isToken = (input: RequestInfo | URL) => new URL(input instanceof Request ? input.url : String(input)).pathname === '/oauth/token'

const lossyFetch = (async (input: RequestInfo | URL, init?: RequestInit) => {
  if (lose && isToken(input)) {
    const how = lose
    lose = null
    if (how === 'body') {
      const res = await globalThis.fetch(input as never, init)
      await res.arrayBuffer()
      const body = new ReadableStream({
        start(c) {
          c.enqueue(new TextEncoder().encode('{"access_'))
          c.error(new TypeError('terminated'))
        },
      })
      return new Response(body, { status: res.status, headers: res.headers })
    }
    if (how === 'after') await globalThis.fetch(input as never, init)
    throw new TypeError('fetch failed', { cause: Object.assign(new Error('read ECONNRESET'), { code: 'ECONNRESET' }) })
  }
  return globalThis.fetch(input as never, init)
}) as typeof globalThis.fetch

async function call(method: string, params: Record<string, unknown>) {
  return JSON.parse((await helper.handle(JSON.stringify({ jsonrpc: '2.0', id: 1, method, params })))!)
}

const sessionsFile = () => readFile(join(dir, 'oauth-sessions.json'), 'utf8').then((s) => JSON.parse(s) as Record<string, unknown>)

async function signIn() {
  const keyFile = join(dir, 'agent.json')
  const { result: key } = await call('key.public', { keyFile })
  pds.enroll(key.jkt)
  const out = await call('oauth.login', { account: pds.handle, keyFile, scope: SCOPE })
  assert.ifError(out.error)
}

before(async () => {
  pds = await startMockPds()
  dir = await mkdtemp(join(tmpdir(), 'spaces-refresh-'))
  helper = new Helper((level, message, meta) => logs.push({ level, message, meta }), lossyFetch)
  await call('init', { stateDir: dir, userAgent: 'at_mcp/9.9.9', plcDirectoryUrl: pds.url, handleResolver: pds.url, allowHttp: true })
  helper.oauth!.budget = new SignInBudget(100_000)
  await call('key.generate', { keyFile: join(dir, 'agent.json') })
  await signIn()
})

after(() => pds.close())

test('a forced refresh sends one refresh to the PDS, not two', async () => {
  const before = pds.refreshes
  assert.ifError((await call('oauth.credentials', { did: pds.did, refresh: true })).error)
  assert.equal(pds.refreshes, before + 1)
})

test('a refresh that never reached the PDS is indeterminate, keeps the session, and the retry works', async () => {
  lose = 'before'
  const first = await call('oauth.credentials', { did: pds.did, refresh: true })
  assert.equal(first.error.data.class, 'indeterminate')
  assert.equal(first.error.data.code, 'refresh_unknown')
  assert.match(first.error.message, /ECONNRESET|fetch failed/)
  assert.ok((await sessionsFile())[pds.did], 'the session is still on disk')
  const again = await call('oauth.credentials', { did: pds.did, refresh: true })
  assert.ifError(again.error)
  assert.equal(again.result.accessToken, pds.lastAccessToken)
  assert.equal((await call('oauth.status', { did: pds.did })).result.held, true)
})

test('a token endpoint answering 503 is indeterminate and keeps the session', async () => {
  pds.refuseRefresh = true
  try {
    const out = await call('oauth.credentials', { did: pds.did, refresh: true })
    assert.equal(out.error.data.class, 'indeterminate')
    assert.equal(out.error.data.code, 'refresh_unknown')
    assert.ok((await sessionsFile())[pds.did])
  } finally {
    pds.refuseRefresh = false
  }
  assert.ifError((await call('oauth.credentials', { did: pds.did, refresh: true })).error)
})

test("a refresh the PDS answered but whose answer was lost: first indeterminate, never session_lost; the spent token's refusal ends the session, said with why", async () => {
  // The issue's sequence against 0.4.9: both calls answered session_lost,
  // the first while the session was still on disk, and nothing was logged.
  lose = 'after'
  const first = await call('oauth.credentials', { did: pds.did, refresh: true })
  assert.equal(first.error.data.class, 'indeterminate')
  assert.notEqual(first.error.data.code, 'session_lost')
  assert.ok((await sessionsFile())[pds.did], 'kept: the helper cannot know the token was spent')
  assert.ok(logs.some((l) => l.level === 'warning' && /refresh failed without an answer/.test(l.message) && l.meta?.did === pds.did))

  // The retry presents the token the PDS spent: refused, a real loss.
  const out = await call('oauth.credentials', { did: pds.did, refresh: true })
  assert.equal(out.error.data.class, 'auth_refused')
  assert.equal(out.error.data.code, 'session_lost')
  assert.deepEqual(await sessionsFile(), {})

  const said = logs.find((l) => l.level === 'warning' && /oauth session deleted/.test(l.message))
  assert.ok(said, 'the deletion is logged')
  assert.equal(said!.meta?.did, pds.did)
  assert.match(String(said!.meta?.cause), /TokenRefreshError/)
  assert.match(String(said!.meta?.cause), /earlier refresh at .* got no answer/)
  assert.doesNotMatch(JSON.stringify(logs), /"rt-[0-9a-f]+|at-[0-9a-f]{24}/, 'no token in any log line')

  const status = (await call('oauth.status', { did: pds.did })).result
  assert.equal(status.held, false)
  assert.match(status.lost.at, /^\d{4}-\d\d-\d\dT/)
  assert.match(status.lost.cause, /TokenRefreshError/)

  // A new sign-in clears the loss.
  await signIn()
  const now = (await call('oauth.status', { did: pds.did })).result
  assert.equal(now.held, true)
  assert.equal(now.lost, undefined)
})

test('a network failure inside a refresh is never read by the OAuth client as an invalid session', async () => {
  // A raw TypeError from fetch, anywhere in the refresh, would make the
  // client delete the session (isInvalidSessionError).
  const { networkFailuresApart } = await import('../src/oauth.ts')
  const failing = networkFailuresApart((async () => {
    throw new TypeError('fetch failed')
  }) as never)
  await assert.rejects(failing('https://pds.example/oauth/token'), (err: Error) => !(err instanceof TypeError) && err.name === 'NetworkFailure')
})

test('an answer cut off while its body is read (headers came, then the connection dropped) is indeterminate and keeps the session', async () => {
  await signIn()
  for (const status of ['ok', '503'] as const) {
    if (status === '503') pds.refuseRefresh = true
    lose = 'body'
    try {
      const out = await call('oauth.credentials', { did: pds.did, refresh: true })
      assert.equal(out.error.data.class, 'indeterminate', status)
      assert.equal(out.error.data.code, 'refresh_unknown', status)
      assert.ok((await sessionsFile())[pds.did], `${status}: the session is still on disk`)
    } finally {
      pds.refuseRefresh = false
    }
  }
})

test('with a login key, a refresh that keeps getting no answer logs in again after three in a row', async () => {
  await signIn()
  const keyFile = join(dir, 'agent.json')
  const relogin = { account: pds.handle, keyFile, scope: SCOPE }
  const consents = pds.consents
  pds.refuseRefresh = true
  try {
    for (let i = 0; i < 3; i++) {
      const out = await call('oauth.credentials', { did: pds.did, refresh: true, relogin })
      assert.equal(out.error.data.code, 'refresh_unknown')
    }
    assert.equal(pds.consents, consents)
    const fourth = await call('oauth.credentials', { did: pds.did, refresh: true, relogin })
    assert.ifError(fourth.error)
    assert.equal(pds.consents, consents + 1)
    // The PDS still failing: no further login for ten minutes, however
    // many calls come, so an outage doesn't spend the sign-in budget.
    for (let i = 0; i < 6; i++) {
      const out = await call('oauth.credentials', { did: pds.did, refresh: true, relogin })
      assert.equal(out.error.data.code, 'refresh_unknown')
    }
    assert.equal(pds.consents, consents + 1)
  } finally {
    pds.refuseRefresh = false
  }
})
