import { calculateJwkThumbprint } from 'jose'
import { test, before, after } from 'node:test'
import assert from 'node:assert/strict'
import { mkdtemp, stat, writeFile, chmod, readFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { Helper } from '../src/main.ts'
import { SignInBudget } from '../src/signin_budget.ts'
import { retryAfterSeconds, rateLimitResetSeconds } from '../src/oauth.ts'
import { startMockPds, type MockPds } from './mock-pds.ts'

const SCOPE = 'atproto transition:generic'

let pds: MockPds
let dir: string
let helper: Helper
const logs: string[] = []
const logged: { message: string; meta?: Record<string, unknown> }[] = []

async function call(method: string, params: Record<string, unknown>) {
  const out = JSON.parse((await helper.handle(JSON.stringify({ jsonrpc: '2.0', id: 1, method, params })))!)
  return out
}

before(async () => {
  pds = await startMockPds()
  dir = await mkdtemp(join(tmpdir(), 'spaces-helper-'))
  helper = new Helper((level, message, meta) => {
    logs.push(`${level} ${message}`)
    logged.push({ message, meta: meta as Record<string, unknown> | undefined })
  })
  const init = await call('init', {
    stateDir: dir,
    userAgent: 'at_mcp/9.9.9',
    plcDirectoryUrl: pds.url,
    handleResolver: pds.url,
    allowHttp: true,
  })
  assert.equal(init.result.protocol, 1)
  // These tests sign in far more often than the PDS's limit allows a real
  // address; the budget has tests of its own below.
  helper.oauth!.budget = new SignInBudget(100_000)
})

after(() => pds.close())

test('a new key file is 0600 and answers only its public parts', async () => {
  const keyFile = join(dir, 'gen.json')
  const out = await call('key.generate', { keyFile })
  assert.match(out.result.didKey, /^did:key:zDn/)
  assert.deepEqual(Object.keys(out.result).sort(), ['didKey', 'jkt'])
  assert.equal((await stat(keyFile)).mode & 0o777, 0o600)
  const again = await call('key.generate', { keyFile })
  assert.equal(again.error.data.class, 'indeterminate')
  assert.deepEqual((await call('key.public', { keyFile })).result, out.result)
})

test('a key file others may read is refused before anything is signed', async () => {
  const keyFile = join(dir, 'loose.json')
  await call('key.generate', { keyFile })
  await chmod(keyFile, 0o644)
  const out = await call('oauth.login', { account: pds.handle, keyFile, scope: SCOPE })
  assert.equal(out.error.data.class, 'refused')
  assert.equal(out.error.data.code, 'file_insecure')
  assert.equal(pds.consents, 0)
})

test('the account key approves a login: preview, check, signed consent, code, tokens', async () => {
  const keyFile = join(dir, 'agent.json')
  const { result: key } = await call('key.generate', { keyFile })
  pds.enroll(key.jkt)
  const out = await call('oauth.login', { account: pds.handle, keyFile, scope: SCOPE })
  assert.ifError(out.error)
  assert.equal(out.result.did, pds.did)
  assert.equal(pds.previews, 1)
  assert.equal(pds.consents, 1)

  const creds = await call('oauth.credentials', { did: pds.did })
  assert.equal(creds.result.accessToken, pds.lastAccessToken)
  assert.equal(creds.result.serviceUrl, pds.url)
  assert.equal(creds.result.dpopJwk.kty, 'EC')
  assert.ok(creds.result.dpopJwk.d, 'the session DPoP key, which at_mcp signs requests with')
  // P-256, though the server lists ES256K first: proto_rune signs ES256 only.
  assert.equal(creds.result.dpopJwk.crv, 'P-256')
  // The login key is not the session's DPoP key.
  assert.notEqual(creds.result.dpopJwk.x, key.jkt)
  assert.equal((await stat(join(dir, 'oauth-sessions.json'))).mode & 0o777, 0o600)
  assert.ok(pds.userAgents.every((ua) => ua === 'at_mcp/9.9.9'), pds.userAgents.join(','))
})

// A JWK's thumbprint, as the PDS knows a key (`jkt`).
const thumb = ({ kty, crv, x, y }: Record<string, string>) => calculateJwkThumbprint({ kty, crv, x, y }, 'sha256')

test('a one-off sign-in for a wider scope replaces nothing, and endOnce revokes it at the PDS', async () => {
  // delete_agent's sign-in for deleteAgent alone (at_mcp#501): the
  // account's own session, its scope and the session file stay as they were.
  const keyFile = join(dir, 'agent.json')
  const wider = `${SCOPE} rpc:town.delve.agent.deleteAgent?aud=did:web:pds.test%23atproto_pds`
  const before = (await call('oauth.credentials', { did: pds.did })).result
  const file = await readFile(join(dir, 'oauth-sessions.json'), 'utf8')
  const consents = pds.consents
  const revoked = pds.revoked

  const once = await call('oauth.loginOnce', { account: pds.handle, keyFile, scope: wider })
  assert.ifError(once.error)
  assert.equal(once.result.did, pds.did)
  assert.ok(once.result.handle)
  assert.equal(once.result.scope, wider)
  // A DPoP key of its own, not the login key, which at_mcp signs with.
  assert.ok(once.result.dpopJwk.d)
  const { result: key } = await call('key.public', { keyFile })
  assert.notEqual(pds.lastTokenJkt, key.jkt)
  assert.notEqual(await thumb(once.result.dpopJwk), key.jkt)
  assert.notEqual(once.result.accessToken, before.accessToken)
  assert.equal(pds.consents, consents + 1)

  const after = (await call('oauth.credentials', { did: pds.did })).result
  assert.equal(after.accessToken, before.accessToken)
  assert.equal(after.scope, before.scope)
  assert.equal(await readFile(join(dir, 'oauth-sessions.json'), 'utf8'), file)

  const ended = await call('oauth.endOnce', { handle: once.result.handle })
  assert.deepEqual(ended.result, { ended: true })
  assert.equal(pds.revoked, revoked + 1)
  // Once only: a second end is nothing.
  assert.deepEqual((await call('oauth.endOnce', { handle: once.result.handle })).result, { ended: false })
  // The account's own session still works.
  assert.equal((await call('oauth.credentials', { did: pds.did })).result.accessToken, before.accessToken)
})

test("a one-off sign-in bound to the login key mints its service auth here, and the key's private part never leaves the helper", async () => {
  // approve_key's sign-in: the PDS mints approveKey's service auth only for
  // a session whose token's jkt is the login key (an own key session).
  const keyFile = join(dir, 'agent.json')
  const wider = `${SCOPE} rpc:town.delve.agent.approveKey?aud=did:web:pds.test%23atproto_pds`
  const before = (await call('oauth.credentials', { did: pds.did })).result
  const { result: key } = await call('key.public', { keyFile })

  const once = await call('oauth.loginOnce', { account: pds.handle, keyFile, scope: wider, bindLoginKey: true })
  assert.ifError(once.error)
  assert.equal(pds.lastTokenJkt, key.jkt)
  assert.equal(await thumb(once.result.dpopJwk), key.jkt)
  assert.equal(once.result.dpopJwk.d, undefined)
  assert.doesNotMatch(JSON.stringify(once.result), /"d"/)
  // The account's saved session keeps a DPoP key of its own.
  assert.notEqual(await thumb(before.dpopJwk), key.jkt)

  const minted = await call('oauth.serviceAuthOnce', { handle: once.result.handle, aud: 'did:web:pds.test#atproto_pds', lxm: 'town.delve.agent.approveKey' })
  assert.ifError(minted.error)
  assert.match(minted.result.token, /^svc\./)
  assert.deepEqual(pds.serviceAuths.at(-1), { lxm: 'town.delve.agent.approveKey', aud: 'did:web:pds.test#atproto_pds', jkt: key.jkt })

  // The PDS's refusal is said as its own, a refusal.
  pds.refuseServiceAuth = { status: 400, message: 'Only Delvetown itself, or this account\'s own key, can mint service auth' }
  try {
    const refusedMint = await call('oauth.serviceAuthOnce', { handle: once.result.handle, aud: 'did:web:pds.test#atproto_pds', lxm: 'town.delve.agent.approveKey' })
    assert.equal(refusedMint.error.data.class, 'refused')
    assert.equal(refusedMint.error.data.status, 400)
    assert.match(refusedMint.error.message, /^Home PDS service-token issuance failed: Only Delvetown itself/)
  } finally {
    pds.refuseServiceAuth = undefined
  }

  // Ended, nothing mints with it.
  assert.deepEqual((await call('oauth.endOnce', { handle: once.result.handle })).result, { ended: true })
  const ended = await call('oauth.serviceAuthOnce', { handle: once.result.handle, aud: 'did:web:pds.test#atproto_pds', lxm: 'town.delve.agent.approveKey' })
  assert.equal(ended.error.data.code, 'once_ended')
})

test("deleteSelfOnce deletes only the one-off session's own account, over the session bound to the login key", async () => {
  const keyFile = join(dir, 'agent.json')
  const wider = `${SCOPE} rpc:town.delve.agent.deleteSelf?aud=did:web:pds.test%23atproto_pds`
  const { result: key } = await call('key.public', { keyFile })
  const once = await call('oauth.loginOnce', { account: pds.handle, keyFile, scope: wider, bindLoginKey: true })
  assert.ifError(once.error)

  // The PDS's refusals keep their XRPC names as the code.
  for (const [status, error, cls] of [
    [401, 'RootCredentialRequired', 'refused'],
    [400, 'HasAgents', 'refused'],
    [400, 'AgentStopped', 'refused'],
    [503, 'GroupCheckUnavailable', 'indeterminate'],
  ] as const) {
    pds.refuseDeleteSelf = { status, error, message: `no: ${error}` }
    try {
      const refusedDelete = await call('oauth.deleteSelfOnce', { handle: once.result.handle })
      assert.equal(refusedDelete.error.data.code, error)
      assert.equal(refusedDelete.error.data.class, cls)
      assert.equal(refusedDelete.error.data.status, status)
    } finally {
      pds.refuseDeleteSelf = undefined
    }
  }

  const deleted = await call('oauth.deleteSelfOnce', { handle: once.result.handle })
  assert.ifError(deleted.error)
  assert.deepEqual(deleted.result, { deleted: true })
  assert.deepEqual(pds.deleteSelfs.at(-1), { body: { did: pds.did }, jkt: key.jkt })

  assert.deepEqual((await call('oauth.endOnce', { handle: once.result.handle })).result, { ended: true })
  const ended = await call('oauth.deleteSelfOnce', { handle: once.result.handle })
  assert.equal(ended.error.data.code, 'once_ended')
})

test('a one-off session whose revoke fails is retried once, and the failure logged at error', async () => {
  // OAuthSession.signOut swallows a failed revoke (security review of
  // at_mcp#501): endOnce revokes at the endpoint itself so a failure shows.
  const keyFile = join(dir, 'agent.json')
  const wider = `${SCOPE} rpc:town.delve.agent.deleteAgent?aud=did:web:pds.test%23atproto_pds`
  const once = await call('oauth.loginOnce', { account: pds.handle, keyFile, scope: wider })
  assert.ifError(once.error)
  const revoked = pds.revoked
  const live = pds.liveRefreshTokens()
  pds.refuseRevoke = true
  try {
    const ended = await call('oauth.endOnce', { handle: once.result.handle })
    assert.deepEqual(ended.result, { ended: true })
  } finally {
    pds.refuseRevoke = false
  }
  assert.equal(pds.revoked, revoked)
  assert.equal(pds.liveRefreshTokens(), live)
  assert.ok(logs.some((l) => l.startsWith('error revoking a one-off session at its server failed twice')))
  assert.ok(!logs.some((l) => l.includes(once.result.accessToken)), 'no token in the log')
  // Forgotten here all the same.
  assert.deepEqual((await call('oauth.endOnce', { handle: once.result.handle })).result, { ended: false })
})

test('credentials asked with refresh get a new token; the old one is not answered again', async () => {
  const before = (await call('oauth.credentials', { did: pds.did })).result.accessToken
  const fresh = await call('oauth.credentials', { did: pds.did, refresh: true })
  assert.notEqual(fresh.result.accessToken, before)
  assert.equal(fresh.result.accessToken, pds.lastAccessToken)
})

test('a session asked for another scope than at_mcp asks for now signs in again once, with the key', async () => {
  // An upgrade that asks for more: at_mcp 0.5.0 after 0.4.9 (staging
  // rd-20261204-2218-l7). The session at_mcp keeps was asked for SCOPE.
  const keyFile = join(dir, 'agent.json')
  const wider = `${SCOPE} transition:chat.bsky`
  const consents = pds.consents
  const asked = async () => JSON.parse(await readFile(join(dir, 'oauth-session-scopes.json'), 'utf8'))

  const revoked = pds.revoked
  // A start asks for several things at once: one sign-in for them all.
  const [out, other] = await Promise.all([
    call('oauth.credentials', { did: pds.did, relogin: { account: pds.handle, keyFile, scope: wider } }),
    call('oauth.credentials', { did: pds.did, relogin: { account: pds.handle, keyFile, scope: wider } }),
  ])
  assert.ifError(out.error)
  assert.ifError(other.error)
  assert.equal(pds.consents, consents + 1, 'signed in again for the wider scope, once')
  assert.equal(pds.revoked, revoked + 1, 'and the session it replaced is revoked')
  assert.ok(logs.some((l) => l.startsWith('info oauth session widened: signed in again for the scope this release asks for')))
  assert.ok(JSON.stringify(await asked()).includes('transition:chat.bsky'))

  // The same scope again: nothing new.
  assert.ifError((await call('oauth.credentials', { did: pds.did, relogin: { account: pds.handle, keyFile, scope: wider } })).error)
  assert.equal(pds.consents, consents + 1)

  // Back to SCOPE, for the tests after this one: once more.
  assert.ifError((await call('oauth.credentials', { did: pds.did, relogin: { account: pds.handle, keyFile, scope: SCOPE } })).error)
  assert.equal(pds.consents, consents + 2)
})

test('a sign-in for a new scope that is refused keeps the session it has, says why, and waits before trying again', async () => {
  const keyFile = join(dir, 'agent.json')
  const wider = `${SCOPE} transition:chat.bsky`
  const { result: key } = await call('key.public', { keyFile })
  // The PDS refuses the key's sign-in now (as it would a permission whose
  // lexicon it can't resolve); the session it issued before still works.
  pds.refuseLogins = true
  const consents = pds.consents
  try {
    const out = await call('oauth.credentials', { did: pds.did, relogin: { account: pds.handle, keyFile, scope: wider } })
    assert.ifError(out.error)
    assert.ok(out.result.accessToken, 'still answered with the session it has')
    assert.ok(out.result.widenRefused, 'and says the new sign-in was refused')
    // The PDS's text, as one line of at most 400 characters.
    assert.match(out.result.widenRefused, /Unable to resolve Lexicon schema town\.delve\.agent\.inbox/)
    assert.ok(out.result.widenRefused.length <= 400)
    assert.doesNotMatch(out.result.widenRefused, /[\u0000-\u001f]/)
    assert.ok(logs.some((l) => l.startsWith('info oauth session not widened for this release')))
    // Its log line carries the PDS's text capped too.
    const line = logged.find((l) => l.message.startsWith('oauth session not widened for this release'))
    assert.ok(line && String(line.meta?.cause).length <= 400 && !/[\u0000-\u001f]/.test(String(line.meta?.cause)))

    // Not tried again at the next call: an hour first.
    const tries = pds.previews
    const again = await call('oauth.credentials', { did: pds.did, relogin: { account: pds.handle, keyFile, scope: wider } })
    assert.ifError(again.error)
    assert.equal(pds.previews, tries)
    assert.ok(again.result.widenRefused)
  } finally {
    pds.refuseLogins = false
    pds.enroll(key.jkt)
  }
  assert.equal(pds.consents, consents)

  // Asked for what it holds: nothing left to say.
  const same = await call('oauth.credentials', { did: pds.did, relogin: { account: pds.handle, keyFile, scope: SCOPE } })
  assert.ifError(same.error)
  assert.equal(same.result.widenRefused, undefined)
})

test('a sign-in for a new scope that fails for now (the PDS down a moment) is not said to be refused, and is tried again soon', async () => {
  const keyFile = join(dir, 'agent.json')
  const wider = `${SCOPE} transition:chat.bsky`
  pds.loginsDown = true
  const consents = pds.consents
  try {
    const out = await call('oauth.credentials', { did: pds.did, relogin: { account: pds.handle, keyFile, scope: wider } })
    assert.ifError(out.error)
    assert.ok(out.result.accessToken, 'still answered with the session it has')
    assert.equal(out.result.widenRefused, undefined, 'nothing refused it')
    assert.ok(logs.some((l) => l.startsWith('info oauth session not widened yet')))
  } finally {
    pds.loginsDown = false
  }
  assert.equal(pds.consents, consents)
  // Back to what it holds, for the tests after this one.
  assert.ifError((await call('oauth.credentials', { did: pds.did, relogin: { account: pds.handle, keyFile, scope: SCOPE } })).error)
})

test('a preview that is not the request this helper made is never signed', async () => {
  const keyFile = join(dir, 'agent.json')
  const consents = pds.consents
  for (const change of [
    (p: Record<string, unknown>) => ({ ...p, scope: `${p.scope} account:email` }),
    (p: Record<string, unknown>) => ({ ...p, client_id: 'https://evil.example/client.json' }),
    (p: Record<string, unknown>) => ({ ...p, redirect_uri: 'https://evil.example/cb' }),
    (p: Record<string, unknown>) => ({ ...p, login_hint: 'someone.else' }),
  ]) {
    pds.previewOverride = change
    const out = await call('oauth.login', { account: pds.handle, keyFile, scope: SCOPE })
    assert.equal(out.error.data.code, 'preview_mismatch')
    assert.equal(out.error.data.class, 'refused')
  }
  pds.previewOverride = undefined
  assert.equal(pds.consents, consents)
})

test('a session that can no longer refresh logs in again with the key, quietly', async () => {
  const keyFile = join(dir, 'agent.json')
  // The server forgets every refresh token: the next refresh fails.
  const { result: key } = await call('key.public', { keyFile })
  pds.revokeKey()
  pds.enroll(key.jkt)
  const consents = pds.consents
  const out = await call('oauth.credentials', {
    did: pds.did,
    refresh: true,
    relogin: { account: pds.handle, keyFile, scope: SCOPE },
  })
  assert.ifError(out.error)
  assert.equal(out.result.accessToken, pds.lastAccessToken)
  assert.equal(pds.consents, consents + 1)
  assert.ok(logs.some((l) => l.startsWith('info oauth session could not be refreshed')))
})

test('a refresh that keeps failing is logged once, and again only after a refresh has worked', async () => {
  const keyFile = join(dir, 'agent.json')
  const { result: key } = await call('key.public', { keyFile })
  const said = () => logs.filter((l) => l.startsWith('info oauth session could not be refreshed')).length
  const failOnce = async () => {
    pds.revokeKey()
    pds.enroll(key.jkt)
    const out = await call('oauth.credentials', {
      did: pds.did,
      refresh: true,
      relogin: { account: pds.handle, keyFile, scope: SCOPE },
    })
    assert.ifError(out.error)
  }
  // A refresh that works ends any earlier run of failures.
  assert.ifError((await call('oauth.credentials', { did: pds.did, refresh: true })).error)
  const before = said()
  await failOnce()
  await failOnce()
  await failOnce()
  assert.equal(said(), before + 1)
  assert.ifError((await call('oauth.credentials', { did: pds.did, refresh: true })).error)
  await failOnce()
  assert.equal(said(), before + 2)
})

test('a key the PDS refuses is auth_refused, and says a principal may have replaced it', async () => {
  const keyFile = join(dir, 'agent.json')
  pds.revokeKey()
  const out = await call('oauth.credentials', {
    did: pds.did,
    refresh: true,
    relogin: { account: pds.handle, keyFile, scope: SCOPE },
  })
  assert.equal(out.error.data.class, 'auth_refused')
  assert.equal(out.error.data.code, 'key_refused')
  assert.match(out.error.message, /principal may have stopped the agent or replaced its key, or its server.s operators may have taken the account down/)
})

test('a join waiting for its principal is a wait (pending_approval), never the key\'s refusal', async () => {
  const keyFile = join(dir, 'agent.json')
  pds.pend(true)
  try {
    const out = await call('oauth.credentials', {
      did: pds.did,
      refresh: true,
      relogin: { account: pds.handle, keyFile, scope: SCOPE },
    })
    assert.equal(out.error.data.class, 'refused')
    assert.equal(out.error.data.code, 'pending_approval')
    assert.match(out.error.message, /waiting for its principal to endorse it \(AccountPendingApproval\)/)
    assert.doesNotMatch(out.error.message, /replaced its key/)
  } finally {
    pds.pend(false)
  }
})

test('a stopped account\'s key refusal carries who stopped it and since when, as the PDS says it', async () => {
  const keyFile = join(dir, 'agent.json')
  pds.stop('This account is stopped by did:plc:peer since 2026-12-07T06:00:00.000Z: ask them, or Grove, to start it (anyone above them can too)')
  try {
    const out = await call('oauth.credentials', {
      did: pds.did,
      refresh: true,
      relogin: { account: pds.handle, keyFile, scope: SCOPE },
    })
    assert.equal(out.error.data.class, 'auth_refused')
    assert.equal(out.error.data.code, 'key_refused')
    assert.match(out.error.message, /\(AgentStopped\): This account is stopped by did:plc:peer since 2026-12-07T06:00:00.000Z/)
  } finally {
    pds.stop(null)
  }
})

test('AgentStopped is the key\'s refusal whatever the status: a 400 carries its description and status, never consent_failed', async () => {
  const keyFile = join(dir, 'agent.json')
  const description = 'This account is stopped since 2026-12-08T04:00:00.000Z while its login key is replaced (started by did:plc:boss): send a key request with the code they gave you; a principal\'s approval of the new key lifts this stop'
  for (const status of [400, 401]) {
    pds.stop(description, status)
    try {
      const out = await call('oauth.credentials', {
        did: pds.did,
        refresh: true,
        relogin: { account: pds.handle, keyFile, scope: SCOPE },
      })
      assert.equal(out.error.data.class, 'auth_refused', String(status))
      assert.equal(out.error.data.code, 'key_refused', String(status))
      assert.equal(out.error.data.error, 'AgentStopped')
      assert.equal(out.error.data.status, status)
      assert.equal(out.error.data.description, description)
      assert.match(out.error.message, /\(AgentStopped\): This account is stopped since 2026-12-08T04:00:00.000Z while its login key is replaced \(started by did:plc:boss\)/)
    } finally {
      pds.stop(null)
    }
  }
})

test('a revoked key answered 400 invalid_token is the key\'s refusal, never consent_failed', async () => {
  const keyFile = join(dir, 'agent.json')
  pds.revokeKey()
  pds.keyRefusalStatus = 400
  try {
    const out = await call('oauth.credentials', {
      did: pds.did,
      refresh: true,
      relogin: { account: pds.handle, keyFile, scope: SCOPE },
    })
    assert.equal(out.error.data.class, 'auth_refused')
    assert.equal(out.error.data.code, 'key_refused')
    assert.match(out.error.message, /\(invalid_token\)/)
    assert.match(out.error.message, /request-key/)
  } finally {
    pds.keyRefusalStatus = undefined
  }
})

test('a paused agent (its principal deactivated) is refused AgentPaused, not key_refused, and keeps its key', async () => {
  const keyFile = join(dir, 'agent.json')
  pds.pause(true)
  try {
    const out = await call('oauth.credentials', {
      did: pds.did,
      refresh: true,
      relogin: { account: pds.handle, keyFile, scope: SCOPE },
    })
    assert.equal(out.error.data.class, 'refused')
    assert.equal(out.error.data.code, 'AgentPaused')
    assert.match(out.error.message, /This agent is paused: its principal's account is deactivated/)
  } finally {
    pds.pause(false)
  }
})

test('with agent authorization off, an account is held: no refresh, no sign-in, until the hold passes', async () => {
  const keyFile = join(dir, 'agent.json')
  const { result: key } = await call('key.public', { keyFile })
  pds.enroll(key.jkt)
  const relogin = { account: pds.handle, keyFile, scope: SCOPE }
  assert.ifError((await call('oauth.credentials', { did: pds.did, refresh: true, relogin })).error)
  pds.switchOff(true)
  try {
    const first = await call('oauth.credentials', { did: pds.did, refresh: true, relogin })
    assert.equal(first.error.data.class, 'refused')
    assert.equal(first.error.data.code, 'AgentAuthorizationOff')
    assert.match(first.error.message, /Agent authorization is off on this server/)
    assert.ok(first.error.data.retryAfter >= 29 && first.error.data.retryAfter <= 30)
    // Held: every call and sweep meanwhile sends nothing at all.
    const sent = { refreshes: pds.refreshes, pars: pds.pars, consents: pds.consents }
    for (let i = 0; i < 5; i++) {
      const again = await call('oauth.credentials', { did: pds.did, refresh: true, relogin })
      assert.equal(again.error.data.code, 'AgentAuthorizationOff')
    }
    assert.deepEqual({ refreshes: pds.refreshes, pars: pds.pars, consents: pds.consents }, sent)
    // An operator's own sign-in (priority) still tries.
    const operator = await call('oauth.credentials', { did: pds.did, refresh: true, relogin: { ...relogin, priority: true } })
    assert.equal(operator.error.data.code, 'AgentAuthorizationOff')
    // Each refusal doubles the hold.
    assert.ok(operator.error.data.retryAfter > 30)
  } finally {
    pds.switchOff(false)
  }
  // Switched back on, an operator's own sign-in (reload, reconnect) works
  // and ends the hold: the next call isn't held.
  const back = await call('oauth.login', { ...relogin, priority: true })
  assert.ifError(back.error)
  assert.ifError((await call('oauth.credentials', { did: pds.did, relogin })).error)
  // As the tests before left it: no key enrolled, no session to refresh.
  pds.revokeKey()
})

test('without a key to log in again, a lost session is auth_refused', async () => {
  const out = await call('oauth.credentials', { did: pds.did, refresh: true })
  assert.equal(out.error.data.class, 'auth_refused')
})

test('an authorization server with no JSON preview is refused as not offering agent authorization', async () => {
  const keyFile = join(dir, 'agent.json')
  const { result: key } = await call('key.public', { keyFile })
  pds.enroll(key.jkt)
  pds.noExtension = true
  const consents = pds.consents
  const out = await call('oauth.login', { account: pds.handle, keyFile, scope: SCOPE })
  pds.noExtension = false
  assert.equal(out.error.data.code, 'signed_authorize_unsupported')
  assert.equal(pds.consents, consents)
})

// Another app's read grant on the account (the town AppView's on its
// inbox): pushed by the app, approved with the account's key, and its
// redirect delivered to the app's callback.
test("another app's grant is approved with the account's key only when it is exactly that app's, for exactly that scope", async () => {
  const { createServer } = await import('node:http')
  const hits: string[] = []
  const app = createServer((req, res) => {
    hits.push(req.url ?? '')
    res.writeHead(200, { 'content-type': 'text/plain' })
    res.end('done')
  })
  await new Promise<void>((r) => app.listen(0, '127.0.0.1', r))
  const origin = `http://127.0.0.1:${(app.address() as { port: number }).port}`
  const clientId = `${origin}/oauth/client-metadata.json`
  const scope = `atproto space:org.atgrp.inbox?authority=self&action=read`
  const keyFile = join(dir, 'grant-key.json')
  const { result: key } = await call('key.generate', { keyFile })
  pds.enroll(key.jkt)

  const push = async (params: Record<string, string>) => {
    const res = await fetch(`${pds.url}/oauth/par`, { method: 'POST', body: new URLSearchParams(params) })
    const { request_uri } = (await res.json()) as { request_uri: string }
    const url = new URL(`${pds.url}/oauth/authorize`)
    url.searchParams.set('client_id', params.client_id)
    url.searchParams.set('request_uri', request_uri)
    return url.toString()
  }
  const request = { client_id: clientId, scope, redirect_uri: `${origin}/oauth/callback`, login_hint: pds.did, state: 's1' }

  try {
    // Another app: refused, nothing signed.
    const before = pds.consents
    const other = await call('oauth.approveFor', {
      keyFile, account: pds.did, clientId: 'https://other.example/client.json', scope, authorizationUrl: await push(request),
    })
    assert.equal(other.error?.data?.code, 'preview_mismatch')
    // A broader scope than the grant at_mcp approves: refused.
    const broad = await call('oauth.approveFor', {
      keyFile, account: pds.did, clientId, scope, authorizationUrl: await push({ ...request, scope: `${scope} transition:generic` }),
    })
    assert.equal(broad.error?.data?.code, 'preview_mismatch')
    // A redirect off the app's own origin: refused.
    const elsewhere = await call('oauth.approveFor', {
      keyFile, account: pds.did, clientId, scope, authorizationUrl: await push({ ...request, redirect_uri: 'https://evil.example/cb' }),
    })
    assert.equal(elsewhere.error?.data?.code, 'preview_mismatch')
    assert.equal(pds.consents, before)

    // Exactly the app and scope: approved, and the app's callback gets the code.
    const ok = await call('oauth.approveFor', { keyFile, account: pds.did, clientId, scope, authorizationUrl: await push(request) })
    assert.ifError(ok.error)
    assert.deepEqual(ok.result, { approved: true, delivered: true, status: 200 })
    assert.equal(pds.consents, before + 1)
    const [hit] = hits
    assert.ok(hit.startsWith('/oauth/callback?'), hit)
    assert.ok(new URLSearchParams(hit.split('?')[1]).get('code'))
  } finally {
    app.close()
  }
})

// The app's callback behind a certificate this machine doesn't trust: the
// failure is said in plain words, with no error object in it.
test("a grant whose app can't be reached securely says so plainly, and that its code wasn't delivered", async () => {
  const { createServer } = await import('node:https')
  const { execFileSync } = await import('node:child_process')
  const { readFile } = await import('node:fs/promises')
  const keyPem = join(dir, 'tls-key.pem')
  const certPem = join(dir, 'tls-cert.pem')
  execFileSync('openssl', [
    'req', '-x509', '-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:prime256v1', '-nodes',
    '-keyout', keyPem, '-out', certPem, '-days', '1', '-subj', '/CN=127.0.0.1',
  ], { stdio: 'ignore' })
  const app = createServer({ key: await readFile(keyPem), cert: await readFile(certPem) }, (_req, res) => {
    res.writeHead(200)
    res.end('done')
  })
  await new Promise<void>((r) => app.listen(0, '127.0.0.1', r))
  const origin = `https://127.0.0.1:${(app.address() as { port: number }).port}`
  const clientId = `${origin}/oauth/client-metadata.json`
  const scope = `atproto space:org.atgrp.inbox?authority=self&action=read`
  const keyFile = join(dir, 'tls-grant-key.json')
  const { result: key } = await call('key.generate', { keyFile })
  pds.enroll(key.jkt)
  const params = { client_id: clientId, scope, redirect_uri: `${origin}/oauth/callback`, login_hint: pds.did, state: 's1' }
  const res = await fetch(`${pds.url}/oauth/par`, { method: 'POST', body: new URLSearchParams(params) })
  const { request_uri } = (await res.json()) as { request_uri: string }
  const url = new URL(`${pds.url}/oauth/authorize`)
  url.searchParams.set('client_id', clientId)
  url.searchParams.set('request_uri', request_uri)

  try {
    const out = await call('oauth.approveFor', { keyFile, account: pds.did, clientId, scope, authorizationUrl: url.toString() })
    assert.equal(out.error?.data?.code, 'callback_failed')
    assert.equal(out.error?.data?.class, 'indeterminate')
    assert.equal(
      out.error.message,
      `Couldn't reach ${new URL(origin).host} securely (its certificate isn't trusted here). The approval's code wasn't delivered, so nothing was sent to the app and it holds no grant.`,
    )
    assert.doesNotMatch(out.error.message, /Error|\{|\[object/)
  } finally {
    app.close()
  }
})

// An outside app, a stock @atproto/oauth-client-node client that isn't
// at_mcp's own, signs in as the account: the helper shows what it asks,
// then approves exactly that with the account's key, and the app finishes
// its session from the callback URL it is handed.
test('an outside app signs in as the account: previewed, then approved with the key, and its session made', async () => {
  const { NodeOAuthClient, buildAtprotoLoopbackClientMetadata } = await import('@atproto/oauth-client-node')
  const store = () => {
    const m = new Map()
    return { set: async (k: string, v: unknown) => void m.set(k, v), get: async (k: string) => m.get(k), del: async (k: string) => void m.delete(k) }
  }
  const scope = 'atproto transition:generic'
  const app = new NodeOAuthClient({
    clientMetadata: buildAtprotoLoopbackClientMetadata({ scope, redirect_uris: ['http://127.0.0.1/app-callback'] }),
    stateStore: store() as never,
    sessionStore: store() as never,
    allowHttp: true,
    plcDirectoryUrl: pds.url,
    handleResolver: pds.url,
    requestLock: async (_n: string, fn: () => Promise<unknown>) => fn(),
  } as never)
  const keyFile = join(dir, 'app-key.json')
  const { result: key } = await call('key.generate', { keyFile })
  pds.enroll(key.jkt)

  const url = (await app.authorize(pds.handle, { scope })).toString()
  const preview = await call('oauth.previewApp', { authorizationUrl: url })
  assert.ifError(preview.error)
  assert.equal(preview.result.scope, scope)
  assert.equal(preview.result.redirectUri, 'http://127.0.0.1/app-callback')
  assert.ok(String(preview.result.clientId).startsWith('http://localhost'))

  // Approved only as previewed: a different scope signs nothing.
  const before = pds.consents
  const wrong = await call('oauth.approveApp', {
    keyFile, account: pds.handle, authorizationUrl: url,
    clientId: preview.result.clientId, scope: 'atproto', redirectUri: preview.result.redirectUri,
  })
  assert.equal(wrong.error?.data?.code, 'preview_mismatch')
  assert.equal(pds.consents, before)

  const ok = await call('oauth.approveApp', {
    keyFile, account: pds.handle, authorizationUrl: url,
    clientId: preview.result.clientId, scope: preview.result.scope, redirectUri: preview.result.redirectUri,
  })
  assert.ifError(ok.error)
  const callback = new URL(ok.result.callbackUrl)
  assert.equal(callback.origin + callback.pathname, 'http://127.0.0.1/app-callback')
  // The app finishes its own session from it.
  const { session } = await app.callback(callback.searchParams)
  assert.equal(session.did, pds.did)
})

// Held by the budget (the PDS limited sign-ins from this address), an
// approval sends nothing, not even the preview, for another client's
// request as for this helper's own.
test('a held budget holds approveApp and approveFor before their preview', async () => {
  const keyFile = join(dir, 'agent.json')
  const saved = helper.oauth!.budget
  const held = new SignInBudget(100_000)
  held.limited(60)
  helper.oauth!.budget = held
  try {
    const before = pds.previews
    const url = `${pds.url}/oauth/authorize?request_uri=urn:held&client_id=${encodeURIComponent("http://localhost")}`
    for (const [method, params] of [
      ['oauth.approveApp', { keyFile, account: pds.handle, authorizationUrl: url, clientId: 'http://localhost', scope: 'atproto', redirectUri: 'http://127.0.0.1/cb' }],
      ['oauth.approveFor', { keyFile, account: pds.did, clientId: 'http://localhost', scope: 'atproto', authorizationUrl: url }],
    ] as const) {
      const out = await call(method, params)
      assert.equal(out.error?.data?.code, 'rate_limited', method)
    }
    assert.equal(pds.previews, before)
  } finally {
    helper.oauth!.budget = saved
  }
})

// A logout says whether the server confirmed the revoke, and drops the
// session here either way.
test('a logout says whether its server revoked the session', async () => {
  const keyFile = join(dir, 'agent.json')
  const login = async () => {
    pds.enroll((await call('key.public', { keyFile })).result.jkt)
    assert.ifError((await call('oauth.login', { account: pds.handle, keyFile, scope: SCOPE })).error)
  }

  await login()
  assert.deepEqual((await call('oauth.logout', { did: pds.did })).result, { did: pds.did, held: false, revoked: true })
  assert.equal((await call('oauth.status', { did: pds.did })).result.held, false)
  // None held: nothing was revoked.
  assert.equal((await call('oauth.logout', { did: pds.did })).result.revoked, false)

  await login()
  pds.refuseRevoke = true
  try {
    assert.deepEqual((await call('oauth.logout', { did: pds.did })).result, { did: pds.did, held: false, revoked: false })
  } finally {
    pds.refuseRevoke = false
  }
  assert.equal((await call('oauth.status', { did: pds.did })).result.held, false)

  // The check itself can't be made: unknown, never true.
  await login()
  pds.refuseRefresh = true
  try {
    assert.deepEqual((await call('oauth.logout', { did: pds.did })).result, { did: pds.did, held: false, revoked: 'unknown' })
  } finally {
    pds.refuseRefresh = false
  }
  assert.equal((await call('oauth.status', { did: pds.did })).result.held, false)
})

// The PDS grants the scope spelled out (a permission set expanded), other
// text than asked for, while the loopback client's id is made from the scope
// asked for. Refresh and revoke go as the client the session was issued to:
// as any other, the PDS refuses the refresh and answers a revoke 200 having
// revoked nothing.
test('a session granted an expanded scope refreshes and is revoked as the client it was issued to', async () => {
  const keyFile = join(dir, 'expanded.json')
  pds.enroll((await call('key.generate', { keyFile })).result.jkt)
  await call('oauth.logout', { did: pds.did })
  pds.expandScope = true
  try {
    const consents = pds.consents
    const live = pds.liveRefreshTokens()
    const login = await call('oauth.login', { account: pds.handle, keyFile, scope: SCOPE })
    assert.ifError(login.error)
    assert.notEqual(login.result.scope, SCOPE, 'the granted scope is the expanded one')

    // A refresh as the session's own client: no new login.
    const refreshes = pds.refreshes
    assert.ifError((await call('oauth.credentials', { did: pds.did, refresh: true })).error)
    assert.ok(pds.refreshes > refreshes, 'it refreshed')
    assert.equal(pds.consents, consents + 1)

    const refused = pds.revokesRefused
    const out = await call('oauth.logout', { did: pds.did })
    assert.ifError(out.error)
    assert.equal(out.result.revoked, true)
    assert.equal(pds.revokesRefused, refused, 'no revoke went as another client')
    assert.equal(pds.liveRefreshTokens(), live, 'no token row of this session is left on the PDS')
  } finally {
    pds.expandScope = false
  }
})

// Asked as another client than the session's, a refresh is refused and a
// revoke answered 200 with nothing revoked: that is never said to be a
// revoke.
test('a logout as another client than the session was issued to is never said to have revoked it', async () => {
  const keyFile = join(dir, 'mismatch.json')
  pds.enroll((await call('key.generate', { keyFile })).result.jkt)
  await call('oauth.logout', { did: pds.did })
  const live = pds.liveRefreshTokens()
  assert.ifError((await call('oauth.login', { account: pds.handle, keyFile, scope: SCOPE })).error)
  assert.equal(pds.liveRefreshTokens(), live + 1)

  // The scope its client is made from, as it would be for a session kept
  // before it was saved: other text, so another client.
  const scopes = join(dir, 'oauth-session-scopes.json')
  await writeFile(scopes, JSON.stringify({ [pds.did]: { scope: `${SCOPE} account:email` } }))
  await chmod(scopes, 0o600)

  const refused = pds.revokesRefused
  const out = await call('oauth.logout', { did: pds.did })
  assert.ifError(out.error)
  assert.equal(out.result.revoked, 'unknown')
  assert.ok(pds.revokesRefused > refused, 'the revoke went as another client')
  assert.equal(pds.liveRefreshTokens(), live + 1, 'and the PDS still holds the session')
  assert.equal((await call('oauth.status', { did: pds.did })).result.held, false)
  pds.revokeKey()
})

// An account with no login key here (one on any host) signs in once in a
// browser: the link, then the address the browser ended on. Only that
// address, from a sign-in begun here, is taken.
async function personApproves(link: string, as = '1') {
  const at = new URL(link)
  at.searchParams.set('as_person', as)
  const res = await fetch(at, { redirect: 'manual' })
  return String(res.headers.get('location'))
}

test('a sign-in a person approves in a browser: begun here, finished from the address it ended on, and nothing else', async () => {
  await call('oauth.logout', { did: pds.did })
  const begun = await call('oauth.begin', { account: pds.handle, did: pds.did, scope: SCOPE })
  assert.ifError(begun.error)
  assert.equal(begun.result.expiresInSeconds, 600)
  const consents = pds.consents
  const landed = await personApproves(begun.result.url)
  assert.ok(landed.startsWith('http://127.0.0.1/callback?'), landed)

  // Not the sign-in's address, or a state no sign-in here began: refused,
  // nothing exchanged.
  const other = await call('oauth.finish', { url: 'https://evil.example/callback?' + new URL(landed).search.slice(1) })
  assert.equal(other.error.data.code, 'not_a_redirect')
  const forged = new URL(landed)
  forged.searchParams.set('state', 'not-a-state-from-here')
  assert.equal((await call('oauth.finish', { url: forged.toString() })).error.data.code, 'not_pending')
  assert.equal((await call('oauth.status', { did: pds.did })).result.held, false)

  const done = await call('oauth.finish', { url: landed })
  assert.ifError(done.error)
  assert.equal(done.result.did, pds.did)
  assert.equal(pds.consents, consents + 1)
  assert.equal((await call('oauth.status', { did: pds.did })).result.held, true)
  assert.ok((await call('oauth.credentials', { did: pds.did })).result.accessToken)

  // Spent: the same address again is not pending.
  assert.equal((await call('oauth.finish', { url: landed })).error.data.code, 'not_pending')
})

// Begun by one process (at_mcp-accounts login --begin) and finished by
// another (--finish): the pending state is kept 0600 in the state folder,
// taken out once by the finish, and dropped past its 10 minutes.
test('a browser sign-in begun with persist is finished by another helper on the same state folder, once', async () => {
  await call('oauth.logout', { did: pds.did })
  const begun = await call('oauth.begin', { account: pds.handle, did: pds.did, scope: SCOPE, persist: true })
  assert.ifError(begun.error)
  const file = join(dir, 'oauth-pending-sign-ins.json')
  assert.equal((await stat(file)).mode & 0o777, 0o600)
  const landed = await personApproves(begun.result.url)

  // Another process: a new helper on the same state folder.
  const other = new Helper(() => {})
  const otherCall = async (method: string, params: Record<string, unknown>) =>
    JSON.parse((await other.handle(JSON.stringify({ jsonrpc: '2.0', id: 1, method, params })))!)
  assert.ifError((await otherCall('init', { stateDir: dir, userAgent: 'at_mcp/9.9.9', plcDirectoryUrl: pds.url, handleResolver: pds.url, allowHttp: true })).error)

  const done = await otherCall('oauth.finish', { url: landed })
  assert.ifError(done.error)
  assert.equal(done.result.did, pds.did)
  assert.equal((await call('oauth.status', { did: pds.did })).result.held, true)
  assert.deepEqual(JSON.parse(await readFile(file, 'utf8')), {}, 'taken out of the file')

  // Spent: the same address again, in either process, is not pending.
  assert.equal((await otherCall('oauth.finish', { url: landed })).error.data.code, 'not_pending')
  assert.equal((await call('oauth.finish', { url: landed })).error.data.code, 'not_pending')
})

test('two finishes of one persisted sign-in at once: one has it, the other finds nothing', async () => {
  await call('oauth.logout', { did: pds.did })
  const begun = await call('oauth.begin', { account: pds.handle, did: pds.did, scope: SCOPE, persist: true })
  const landed = await personApproves(begun.result.url)
  const other = new Helper(() => {})
  const otherCall = async (method: string, params: Record<string, unknown>) =>
    JSON.parse((await other.handle(JSON.stringify({ jsonrpc: '2.0', id: 1, method, params })))!)
  await otherCall('init', { stateDir: dir, userAgent: 'at_mcp/9.9.9', plcDirectoryUrl: pds.url, handleResolver: pds.url, allowHttp: true })
  const [a, b] = await Promise.all([call('oauth.finish', { url: landed }), otherCall('oauth.finish', { url: landed })])
  const codes = [a, b].map((o) => o.error?.data?.code ?? 'ok').sort()
  assert.deepEqual(codes, ['not_pending', 'ok'])
})

test('a persisted browser sign-in past its 10 minutes is refused, and dropped', async () => {
  await call('oauth.logout', { did: pds.did })
  const begun = await call('oauth.begin', { account: pds.handle, did: pds.did, scope: SCOPE, persist: true })
  const landed = await personApproves(begun.result.url)
  const file = join(dir, 'oauth-pending-sign-ins.json')
  const kept = JSON.parse(await readFile(file, 'utf8'))
  for (const k of Object.keys(kept)) kept[k].at -= 11 * 60 * 1000
  await writeFile(file, JSON.stringify(kept))
  await chmod(file, 0o600)

  assert.equal((await call('oauth.finish', { url: landed })).error.data.code, 'expired')
  assert.equal((await call('oauth.status', { did: pds.did })).result.held, false)

  // A finish drops any that lapsed, and so does a helper starting on the
  // folder, with no begin after them.
  const lapse = async () => {
    const all = JSON.parse(await readFile(file, 'utf8'))
    for (const k of Object.keys(all)) all[k].at -= 11 * 60 * 1000
    await writeFile(file, JSON.stringify(all))
    await chmod(file, 0o600)
  }
  await call('oauth.begin', { account: pds.handle, did: pds.did, scope: SCOPE, persist: true })
  await lapse()
  assert.equal((await call('oauth.finish', { url: 'http://127.0.0.1/callback?state=none-here&code=x' })).error.data.code, 'not_pending')
  assert.deepEqual(JSON.parse(await readFile(file, 'utf8')), {}, 'dropped by a finish')

  await call('oauth.begin', { account: pds.handle, did: pds.did, scope: SCOPE, persist: true })
  await lapse()
  const starting = new Helper(() => {})
  await starting.handle(JSON.stringify({ jsonrpc: '2.0', id: 1, method: 'init', params: { stateDir: dir, userAgent: 'at_mcp/9.9.9', plcDirectoryUrl: pds.url, handleResolver: pds.url, allowHttp: true } }))
  // The store serializes its calls: this one runs after the start's prune.
  await starting.oauth!.persisted.keys()
  assert.deepEqual(JSON.parse(await readFile(file, 'utf8')), {}, 'dropped by a helper starting')

  // And a begin drops any other that lapsed.
  await call('oauth.begin', { account: pds.handle, did: pds.did, scope: SCOPE, persist: true })
  const again = JSON.parse(await readFile(file, 'utf8'))
  for (const k of Object.keys(again)) again[k].at -= 11 * 60 * 1000
  await writeFile(file, JSON.stringify(again))
  await chmod(file, 0o600)
  await call('oauth.begin', { account: pds.handle, did: pds.did, scope: SCOPE, persist: true })
  assert.equal(Object.keys(JSON.parse(await readFile(file, 'utf8'))).length, 1)
})

test('a browser sign-in turned down says so, and holds no session', async () => {
  await call('oauth.logout', { did: pds.did })
  const begun = await call('oauth.begin', { account: pds.handle, did: pds.did, scope: SCOPE })
  const landed = new URL(await personApproves(begun.result.url + '&deny=1'))
  const out = await call('oauth.finish', { url: landed.toString() })
  assert.equal(out.error.data.code, 'denied')
  assert.equal((await call('oauth.status', { did: pds.did })).result.held, false)
})

// The page prefills the account asked for, but a person may choose another
// there. That sign-in's session is revoked, and no session another account
// holds here is touched.
test('a browser sign-in as another account than the one asked for keeps nothing, and leaves that account as it was', async () => {
  const other = 'did:plc:otheraccountaaaaaaaaaaaa'
  const before = (await call('oauth.status', { did: other })).result.held
  const begun = await call('oauth.begin', { account: pds.handle, did: pds.did, scope: SCOPE })
  const landed = await personApproves(begun.result.url, 'other')
  const out = await call('oauth.finish', { url: landed })
  assert.equal(out.error.data.code, 'wrong_account')
  assert.match(out.error.message, /not did:plc:agenttest/)
  assert.equal((await call('oauth.status', { did: other })).result.held, before)
})

test('a key alone signs in at the PDS URL, with no account named, and the DID comes back', async () => {
  const keyFile = join(dir, 'paired.json')
  const { result: key } = await call('key.generate', { keyFile })
  // Before the principal has created the account, the key is unknown: refused, nothing saved.
  const early = await call('oauth.login', { account: pds.url, keyFile, scope: SCOPE })
  assert.equal(early.error.data.code, 'key_refused')
  pds.enroll(key.jkt)
  const out = await call('oauth.login', { account: pds.url, keyFile, scope: SCOPE })
  assert.ifError(out.error)
  assert.equal(out.result.did, pds.did)
})

test('signing in by key alone refuses a preview that names any account', async () => {
  const keyFile = join(dir, 'paired.json')
  const consents = pds.consents
  for (const hint of [pds.handle, pds.did, 'someone.else']) {
    pds.previewOverride = (p: Record<string, unknown>) => ({ ...p, login_hint: hint })
    const out = await call('oauth.login', { account: pds.url, keyFile, scope: SCOPE })
    assert.equal(out.error.data.code, 'preview_mismatch', hint)
  }
  pds.previewOverride = undefined
  assert.equal(pds.consents, consents)
})

test('a sign-in the PDS limits is rate_limited, with how long to wait, never a missing extension', async () => {
  const keyFile = join(dir, 'paired.json')
  pds.limitAuthorize = 1
  const out = await call('oauth.login', { account: pds.url, keyFile, scope: SCOPE })
  assert.equal(out.error.data.code, 'rate_limited')
  assert.equal(out.error.data.retryAfter, 42)
  assert.equal(out.error.data.class, 'indeterminate')
  pds.limitAuthorize = 0
  // Until the 42 s have passed, no sign-in leaves this process at all.
  const before = { previews: pds.previews, signed: pds.signedAuthorizes }
  const again = await call('oauth.login', { account: pds.url, keyFile, scope: SCOPE })
  assert.equal(again.error.data.code, 'rate_limited')
  assert.equal(again.error.data.local, true)
  assert.ok(again.error.data.retryAfter > 0 && again.error.data.retryAfter <= 42 * 1.25 + 1, String(again.error.data.retryAfter))
  assert.equal(pds.signedAuthorizes, before.signed)
  helper.oauth!.budget = new SignInBudget(100_000)
})

test('a 429 on a signed authorize holds every later sign-in for its Retry-After: none reaches the PDS', async () => {
  const keyFile = join(dir, 'paired.json')
  let now = 2_000_000
  helper.oauth!.budget = new SignInBudget(100_000, undefined, () => now, (ms) => ms)
  pds.signedLimit = pds.signedAuthorizes
  pds.signedLimited = 0
  const first = await call('oauth.login', { account: pds.url, keyFile, scope: SCOPE })
  assert.equal(first.error.data.code, 'rate_limited')
  assert.equal(first.error.data.retryAfter, 300)
  assert.equal(pds.signedLimited, 1)
  pds.signedLimit = undefined
  const signed = pds.signedAuthorizes
  const sent = { pars: pds.pars, previews: pds.previews }
  now += 299_000
  const held = await call('oauth.login', { account: pds.url, keyFile, scope: SCOPE })
  assert.equal(held.error.data.code, 'rate_limited')
  assert.equal(held.error.data.local, true)
  // The PDS's own limit being waited out: said as the PDS's.
  assert.equal(held.error.data.status, 429)
  assert.equal(pds.signedAuthorizes, signed)
  // Held, it sends nothing at all: no pushed request, no preview.
  assert.deepEqual({ pars: pds.pars, previews: pds.previews }, sent)
  now += 1_000
  const after = await call('oauth.login', { account: pds.url, keyFile, scope: SCOPE })
  assert.ok(after.result, JSON.stringify(after.error))
  helper.oauth!.budget = new SignInBudget(100_000)
})

test('a 429 on the pushed authorization request holds later sign-ins, and says how long', async () => {
  const keyFile = join(dir, 'paired.json')
  let now = 4_000_000
  helper.oauth!.budget = new SignInBudget(100_000, undefined, () => now, (ms) => ms)
  pds.limitPar = 1
  const first = await call('oauth.login', { account: pds.url, keyFile, scope: SCOPE })
  pds.limitPar = 0
  assert.equal(first.error.data.code, 'rate_limited', JSON.stringify(first.error))
  assert.equal(first.error.data.status, 429)
  // The PDS's own Retry-After (the mock's 42 s), not a default.
  assert.equal(first.error.data.retryAfter, 42)
  const signed = pds.signedAuthorizes
  const held = await call('oauth.login', { account: pds.url, keyFile, scope: SCOPE })
  assert.equal(held.error.data.local, true)
  assert.equal(held.error.data.status, 429)
  assert.equal(pds.signedAuthorizes, signed)
  helper.oauth!.budget = new SignInBudget(100_000)
})

test('RateLimit-Reset is a Unix time (as atproto sends it), or seconds when small', () => {
  const now = Date.parse('2026-12-01T04:00:00Z')
  assert.equal(rateLimitResetSeconds(String(now / 1000 + 120), now), 120)
  assert.equal(rateLimitResetSeconds(String(now / 1000 - 5), now), null)
  assert.equal(rateLimitResetSeconds('90', now), 90)
  assert.equal(rateLimitResetSeconds('soon', now), null)
  assert.equal(rateLimitResetSeconds(null, now), null)
})

test('a 429 with only RateLimit-Reset (a Unix time) waits until then, not that many seconds', async () => {
  const keyFile = join(dir, 'paired.json')
  helper.oauth!.budget = new SignInBudget(100_000)
  pds.signedLimit = pds.signedAuthorizes
  pds.signedLimitHeaders = { 'ratelimit-reset': String(Math.floor(Date.now() / 1000) + 120) }
  const out = await call('oauth.login', { account: pds.url, keyFile, scope: SCOPE })
  pds.signedLimit = undefined
  pds.signedLimitHeaders = undefined
  assert.equal(out.error.data.code, 'rate_limited')
  assert.ok(out.error.data.retryAfter >= 118 && out.error.data.retryAfter <= 121, String(out.error.data.retryAfter))
  const held = await call('oauth.login', { account: pds.url, keyFile, scope: SCOPE })
  assert.ok(held.error.data.retryAfter <= 121 * 1.25 + 1, String(held.error.data.retryAfter))
  helper.oauth!.budget = new SignInBudget(100_000)
})

test('Retry-After in seconds or as an HTTP date', () => {
  const now = Date.parse('2026-12-01T04:00:00Z')
  assert.equal(retryAfterSeconds('120', now), 120)
  assert.equal(retryAfterSeconds('Tue, 01 Dec 2026 04:01:30 GMT', now), 90)
  assert.equal(retryAfterSeconds('Tue, 01 Dec 2026 03:59:00 GMT', now), null)
  assert.equal(retryAfterSeconds('0', now), null)
  assert.equal(retryAfterSeconds('soon', now), null)
  assert.equal(retryAfterSeconds(null, now), null)
})

test('a 429 before anything is signed (the PAR or the preview) holds later sign-ins too', async () => {
  const keyFile = join(dir, 'paired.json')
  let now = 3_000_000
  helper.oauth!.budget = new SignInBudget(100_000, undefined, () => now, (ms) => ms)
  pds.limitAuthorize = 1
  const first = await call('oauth.login', { account: pds.url, keyFile, scope: SCOPE })
  assert.equal(first.error.data.code, 'rate_limited')
  pds.limitAuthorize = 0
  const signed = pds.signedAuthorizes
  const held = await call('oauth.login', { account: pds.url, keyFile, scope: SCOPE })
  assert.equal(held.error.data.local, true)
  assert.equal(pds.signedAuthorizes, signed)
  helper.oauth!.budget = new SignInBudget(100_000)
})

test('40 sign-ins by key from one process never reach the PDS limit: 20 go, the rest wait for the window and then go', async () => {
  const keyFile = join(dir, 'paired.json')
  let now = 1_000_000
  helper.oauth!.budget = new SignInBudget(undefined, undefined, () => now, (ms) => ms)
  const start = pds.signedAuthorizes
  // The PDS's own window: 30 signed authorizes from this address, then 429.
  pds.signedLimit = start + 30
  pds.signedLimited = 0
  const outcomes: string[] = []
  const pars = pds.pars
  for (let i = 0; i < 40; i++) {
    const out = await call('oauth.login', { account: pds.url, keyFile, scope: SCOPE })
    outcomes.push(out.result ? 'ok' : `${out.error.data.code}${out.error.data.local ? ':local' : ''}`)
    // at_mcp's own budget, not the PDS's limit: no status.
    if (!out.result) assert.equal(out.error.data.status, undefined)
    now += 1_000
  }
  // The 20 held sent nothing: 20 pushed requests in all.
  assert.equal(pds.pars - pars, 20)
  assert.equal(outcomes.filter((o) => o === 'ok').length, 20, outcomes.join(' '))
  assert.equal(outcomes.filter((o) => o === 'rate_limited:local').length, 20, outcomes.join(' '))
  assert.equal(pds.signedLimited, 0)
  assert.equal(pds.signedAuthorizes - start, 20)
  // Five minutes after the first, the window has room again.
  now += 5 * 60_000
  pds.signedLimit = undefined
  const later = await call('oauth.login', { account: pds.url, keyFile, scope: SCOPE })
  assert.ok(later.result, JSON.stringify(later.error))
  helper.oauth!.budget = new SignInBudget(100_000)
})

test('reloading 40 accounts that hold sessions sends no signed authorize: each session is restored and refreshed', async () => {
  const keyFile = join(dir, 'paired.json')
  const login = await call('oauth.login', { account: pds.url, keyFile, scope: SCOPE })
  assert.ok(login.result, JSON.stringify(login.error))
  const signed = pds.signedAuthorizes
  helper.oauth!.budget = new SignInBudget(1)
  for (let i = 0; i < 40; i++) {
    const out = await call('oauth.credentials', {
      did: login.result.did,
      refresh: i % 2 === 0,
      relogin: { account: login.result.did, keyFile, scope: SCOPE },
    })
    assert.ok(out.result, JSON.stringify(out.error))
  }
  assert.equal(pds.signedAuthorizes, signed)
  helper.oauth!.budget = new SignInBudget(100_000)
})


test("#473: the PDS of an account signed in here is the operator's own, trusted by name; any other PDS is not", async () => {
  assert.equal((await call('oauth.status', { did: pds.did })).result.held, true)
  assert.equal(await helper.oauth!.isOwnService(new URL(pds.url).origin), true)
  assert.equal(await helper.oauth!.isOwnService('https://someone-elses-pds.example.net'), false)
})

// The town AppView asks one grant for both of an agent's inboxes
// (AppView #520/#528), or the invite inbox's alone: at_mcp approves exactly
// either set of scopes, in any order, and nothing else.
test("the AppView's inbox grant is approved for exactly one of the scope sets at_mcp names, in any order; a superset or other parameters are refused", async () => {
  const { createServer } = await import('node:http')
  const app = createServer((_req, res) => {
    res.writeHead(200, { 'content-type': 'text/plain' })
    res.end('done')
  })
  await new Promise<void>((r) => app.listen(0, '127.0.0.1', r))
  const origin = `http://127.0.0.1:${(app.address() as { port: number }).port}`
  const clientId = `${origin}/oauth/client-metadata.json`
  const invite = 'space:org.atgrp.inbox?authority=self&action=read'
  const agent = 'space:town.delve.agent.inbox?authority=self&action=read'
  const scopes = [`atproto ${invite}`, `atproto ${invite} ${agent}`]
  const keyFile = join(dir, 'grant-key-2.json')
  const { result: key } = await call('key.generate', { keyFile })
  pds.enroll(key.jkt)
  const push = async (scope: string) => {
    const params = { client_id: clientId, scope, redirect_uri: `${origin}/oauth/callback`, login_hint: pds.did, state: 's2' }
    const res = await fetch(`${pds.url}/oauth/par`, { method: 'POST', body: new URLSearchParams(params) })
    const { request_uri } = (await res.json()) as { request_uri: string }
    const url = new URL(`${pds.url}/oauth/authorize`)
    url.searchParams.set('client_id', clientId)
    url.searchParams.set('request_uri', request_uri)
    return url.toString()
  }
  const approve = async (asked: string, client = clientId) =>
    call('oauth.approveFor', { keyFile, account: pds.did, clientId: client, scopes, authorizationUrl: await push(asked) })
  try {
    const before = pds.consents
    for (const refusedScope of [
      `atproto ${invite} ${agent} transition:generic`, // a superset
      `atproto ${agent}`, // the agent inbox alone
      `atproto ${invite} space:town.delve.agent.inbox?authority=self&action=read&action=create`, // other parameters
      `${invite} ${agent}`, // without atproto
    ]) {
      const out = await approve(refusedScope)
      assert.equal(out.error?.data?.code, 'preview_mismatch', refusedScope)
    }
    // Another client asking exactly the combined set: refused.
    const other = await call('oauth.approveFor', {
      keyFile, account: pds.did, clientId: 'https://other.example/client.json', scopes, authorizationUrl: await push(`atproto ${invite} ${agent}`),
    })
    assert.equal(other.error?.data?.code, 'preview_mismatch')
    assert.equal(pds.consents, before, 'nothing signed for any of them')

    for (const asked of [`atproto ${invite}`, `atproto ${invite} ${agent}`, `${agent} atproto  ${invite}`]) {
      const out = await approve(asked)
      assert.ifError(out.error)
      assert.equal(out.result.approved, true, asked)
    }
    assert.equal(pds.consents, before + 3)
    // An empty preview against only blank scopes to approve: with the blank
    // entries kept, '' would match '' and the request would be signed.
    const blank = await call('oauth.approveFor', { keyFile, account: pds.did, clientId, scopes: ['', '  '], authorizationUrl: await push('') })
    assert.equal(blank.error?.data?.code, 'preview_mismatch')
    assert.equal(pds.consents, before + 3, 'nothing signed for an empty scope')
  } finally {
    app.close()
  }
})

test('an empty scope among those to approve is never taken: an empty preview matches nothing', async () => {
  const out = await call('oauth.approveFor', {
    keyFile: join(dir, 'agent.json'), account: pds.did, clientId: 'https://app.example/client.json', scopes: ['', '  '],
    authorizationUrl: 'https://pds.example/oauth/authorize?client_id=https%3A%2F%2Fapp.example%2Fclient.json',
  })
  assert.equal(out.error?.data?.code, 'preview_mismatch')
})
