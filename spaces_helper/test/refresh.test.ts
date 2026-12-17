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

let tokenRequests = 0
// The At-Mcp-Tool each request to the PDS carried (src/toolheader.ts).
const toolHeaders: { path: string; tool: string | null }[] = []
const lossyFetch = (async (input: RequestInfo | URL, init?: RequestInit) => {
  if (isToken(input)) tokenRequests++
  if (input instanceof Request) toolHeaders.push({ path: new URL(input.url).pathname, tool: input.headers.get('at-mcp-tool') })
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
  // The hold after a refresh with no answer has a test of its own below.
  helper.oauth!.unknownHoldMs = 0
  await call('key.generate', { keyFile: join(dir, 'agent.json') })
  await signIn()
})

after(() => pds.close())

test('a forced refresh sends one refresh to the PDS, not two', async () => {
  const before = pds.refreshes
  assert.ifError((await call('oauth.credentials', { did: pds.did, refresh: true })).error)
  assert.equal(pds.refreshes, before + 1)
})

test('a refresh during a tool call carries no At-Mcp-Tool, even to an origin the call names', async () => {
  toolHeaders.length = 0
  const before = pds.refreshes
  const out = await call('oauth.credentials', { did: pds.did, refresh: true, atMcpTool: { name: 'create_note', origins: [new URL(pds.url).origin + (new URL(pds.url).port ? '' : ':80')] } })
  assert.ifError(out.error)
  assert.equal(pds.refreshes, before + 1)
  assert.ok(toolHeaders.some((h) => h.path === '/oauth/token'))
  assert.deepEqual(toolHeaders.filter((h) => h.tool !== null), [])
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

// The access token as expired on disk, so the next use of the session
// refreshes it first ('auto'), as an ordinary Spaces call an hour on does.
async function expireToken() {
  const { writeFile } = await import('node:fs/promises')
  const all = (await sessionsFile()) as Record<string, { tokenSet: { expires_at?: string } }>
  all[pds.did].tokenSet.expires_at = new Date(Date.now() - 60_000).toISOString()
  await writeFile(join(dir, 'oauth-sessions.json'), JSON.stringify(all), { mode: 0o600 })
}

// A Spaces call reaches the PDS through the session's own fetch, which
// refreshes inside the OAuth client, not through `credentials` (staging
// rd-20261204-2146-l9, cases 3a, 3b and 3b'). lex-client wraps what it
// throws ("Unexpected fetchHandler() error: ...").
// The session is the one an open space client holds, got before the token
// expired, as a cached space client's is.
type Held = Awaited<ReturnType<NonNullable<Helper['oauth']>['session']>>
async function spacesCall(session: Held) {
  const { classify } = await import('../src/classify.ts')
  try {
    await session.fetchHandler('/xrpc/com.atproto.space.listSpaces', { method: 'GET' })
    return null
  } catch (err) {
    const wrapped = Object.assign(new Error(`Unexpected fetchHandler() error: ${(err as Error).message}`), { name: 'XrpcFetchError', cause: err })
    return classify(wrapped)
  }
}

test("a refresh inside a Spaces call's session fetch that gets no answer is refresh_unknown, logged, and keeps the session", async () => {
  await signIn()
  for (const how of ['before', 'body'] as const) {
    const session = await helper.oauth!.session(pds.did)
    await expireToken()
    const before = logs.filter((l) => /refresh failed without an answer/.test(l.message)).length
    lose = how
    const out = await spacesCall(session)
    assert.equal(out?.data.class, 'indeterminate', how)
    assert.equal(out?.data.code, 'refresh_unknown', how)
    assert.ok((await sessionsFile())[pds.did], `${how}: kept`)
    assert.equal(logs.filter((l) => /refresh failed without an answer/.test(l.message)).length, before + 1, `${how}: logged`)
  }
})

test('after a refresh with no answer, no other refresh of the account is sent for the hold; the first after it decides', async () => {
  await signIn()
  helper.oauth!.unknownHoldMs = 300
  try {
    // The field's sequence: the answer is lost after the PDS spent the
    // token, and other calls follow at once (an inbox sweep at start).
    const session = await helper.oauth!.session(pds.did)
    await expireToken()
    lose = 'after'
    assert.equal((await spacesCall(session))?.data.code, 'refresh_unknown')
    const sent = tokenRequests
    for (let i = 0; i < 3; i++) assert.equal((await spacesCall(session))?.data.code, 'refresh_unknown')
    const forced = await call('oauth.credentials', { did: pds.did, refresh: true })
    assert.equal(forced.error.data.code, 'refresh_unknown')
    assert.equal(tokenRequests, sent, 'no token request during the hold: the spent token is not presented again at once')
    assert.ok((await sessionsFile())[pds.did])

    // After the hold, the next call refreshes once: the PDS spent that
    // token, so it is refused and the session ends, said with why.
    await new Promise((r) => setTimeout(r, 350))
    const after = await call('oauth.credentials', { did: pds.did, refresh: true })
    assert.equal(after.error.data.code, 'session_lost')
    assert.equal(tokenRequests, sent + 1)
    const said = logs.filter((l) => /oauth session deleted/.test(l.message)).at(-1)
    assert.match(String(said?.meta?.cause), /earlier refresh at .* got no answer/)
  } finally {
    helper.oauth!.unknownHoldMs = 0
  }
})

test('after a hold over a refresh the PDS never got, the session goes on', async () => {
  await signIn()
  helper.oauth!.unknownHoldMs = 200
  try {
    const session = await helper.oauth!.session(pds.did)
    await expireToken()
    lose = 'before'
    assert.equal((await spacesCall(session))?.data.code, 'refresh_unknown')
    await new Promise((r) => setTimeout(r, 250))
    const out = await call('oauth.credentials', { did: pds.did })
    assert.ifError(out.error)
    assert.equal(out.result.accessToken, pds.lastAccessToken)
  } finally {
    helper.oauth!.unknownHoldMs = 0
  }
})

test("a sign-in by another process (at_mcp-accounts login while the service runs) replaces the service's open spaces, so the new session isn't spoiled by the old DPoP key", async () => {
  await signIn()
  const space = `at:space/${pds.did}/org.atgrp.inbox/self`
  const first = await helper.spaces!.open(pds.did, space)
  assert.equal(await helper.spaces!.open(pds.did, space), first, 'reused while the session is the same')
  // A refresh keeps the session's key: the open space stays.
  assert.ifError((await call('oauth.credentials', { did: pds.did, refresh: true })).error)
  assert.equal(await helper.spaces!.open(pds.did, space), first)

  // Another helper on the same state folder signs the account in again.
  const other = new Helper(() => {}, globalThis.fetch)
  await other.handle(JSON.stringify({ jsonrpc: '2.0', id: 1, method: 'init', params: { stateDir: dir, userAgent: 'at_mcp/9.9.9', plcDirectoryUrl: pds.url, handleResolver: pds.url, allowHttp: true } }))
  other.oauth!.budget = new SignInBudget(100_000)
  const login = JSON.parse((await other.handle(JSON.stringify({ jsonrpc: '2.0', id: 2, method: 'oauth.login', params: { account: pds.handle, keyFile: join(dir, 'agent.json'), scope: SCOPE } })))!)
  assert.ifError(login.error)

  const again = await helper.spaces!.open(pds.did, space)
  assert.notEqual(again, first, 'opened anew with the new session and its key')
})

test("the refresh lock's name is the OAuth client's own, so the hold is kept by the account's DID", async () => {
  const { readFile } = await import('node:fs/promises')
  const { REFRESH_LOCK_PREFIX } = await import('../src/oauth.ts')
  const lib = await readFile(new URL('../node_modules/@atproto/oauth-client/dist/session-getter.js', import.meta.url), 'utf8')
  const named = /usingLock\(`([^`$]*)\$\{sub\}`/.exec(lib)?.[1]
  assert.ok(named, 'the client names its refresh lock from the sub')
  assert.match(`${named}did:plc:x`, REFRESH_LOCK_PREFIX)
  assert.equal(`${named}did:plc:x`.replace(REFRESH_LOCK_PREFIX, ''), 'did:plc:x')
})
