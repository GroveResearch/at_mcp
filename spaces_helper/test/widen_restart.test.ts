// The upgrade path a person takes: a session saved by 0.4.x, at_mcp
// upgraded, a call that signs in again for the wider scope, then the
// process restarted, twice. The widened session must still be in
// oauth-sessions.json each time, and still work, with no new sign-in.
// (2026-12-08: a log line "oauth session deleted" during the widen was read
// as the new session being lost; it is the client's own revoke of the old
// session in callback(), before it stores the new one.)
import { test, after } from 'node:test'
import assert from 'node:assert/strict'
import { mkdtemp, readFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { Helper } from '../src/main.ts'
import { SignInBudget } from '../src/signin_budget.ts'
import { startMockPds } from './mock-pds.ts'

const OLD = 'atproto transition:generic'
const NEW = `${OLD} transition:chat.bsky`

const pds = await startMockPds()
after(() => pds.close())

async function start(dir: string, logs: string[]) {
  const helper = new Helper((level, message) => logs.push(`${level} ${message}`))
  const call = async (method: string, params: Record<string, unknown>) =>
    JSON.parse((await helper.handle(JSON.stringify({ jsonrpc: '2.0', id: 1, method, params })))!)
  const init = await call('init', { stateDir: dir, userAgent: 'at_mcp/9.9.9', plcDirectoryUrl: pds.url, handleResolver: pds.url, allowHttp: true })
  assert.equal(init.result.protocol, 1)
  helper.oauth!.budget = new SignInBudget(100_000)
  return call
}

const saved = async (dir: string) => JSON.parse(await readFile(join(dir, 'oauth-sessions.json'), 'utf8'))

test('after the widen, the new session survives two restarts and works with no new sign-in', async () => {
  const dir = await mkdtemp(join(tmpdir(), 'widen-restart-'))
  const keyFile = join(dir, 'agent.json')
  const logs: string[] = []

  // 0.4.x: signed in with the key for the old scope.
  let call = await start(dir, logs)
  const { result: key } = await call('key.generate', { keyFile })
  pds.enroll(key.jkt)
  assert.ifError((await call('oauth.login', { account: pds.handle, keyFile, scope: OLD })).error)
  const oldRefresh = (await saved(dir))[pds.did].tokenSet.refresh_token

  // The upgrade: a new process, whose first call asks for the wider scope.
  call = await start(dir, logs)
  const consents = pds.consents
  const widened = await call('oauth.credentials', { did: pds.did, relogin: { account: pds.handle, keyFile, scope: NEW } })
  assert.ifError(widened.error)
  assert.equal(pds.consents, consents + 1, 'signed in once for the wider scope')
  // The client's callback() revokes the old session before storing the new
  // one, and says so through onSessionDeleted: this is that line.
  assert.ok(logs.some((l) => l.startsWith('warning oauth session deleted')), logs.join('\n'))
  const afterWiden = (await saved(dir))[pds.did]
  assert.ok(afterWiden, 'the DID is still in oauth-sessions.json after the widen')
  assert.notEqual(afterWiden.tokenSet.refresh_token, oldRefresh, 'and it is the new session')
  assert.match(afterWiden.tokenSet.scope, /transition:chat\.bsky/)

  for (const n of [1, 2]) {
    call = await start(dir, logs)
    const entry = (await saved(dir))[pds.did]
    assert.ok(entry, `restart ${n}: the DID is in oauth-sessions.json`)
    const status = await call('oauth.status', { did: pds.did })
    assert.equal(status.result?.held, true, `restart ${n}: status says held`)
    // A forced refresh: the stored refresh token is live at the PDS.
    const fresh = await call('oauth.credentials', { did: pds.did, refresh: true, relogin: { account: pds.handle, keyFile, scope: NEW } })
    assert.ifError(fresh.error)
    assert.equal(fresh.result.accessToken, pds.lastAccessToken, `restart ${n}: a refresh works`)
    assert.equal(pds.consents, consents + 1, `restart ${n}: no new sign-in`)
  }
})

test('a DID with no saved session (lost or deleted) signs in at the new scope with the key, and no revoke is sent', async () => {
  const dir = await mkdtemp(join(tmpdir(), 'widen-missing-'))
  const keyFile = join(dir, 'agent.json')
  const logs: string[] = []
  const call = await start(dir, logs)
  const { result: key } = await call('key.generate', { keyFile })
  pds.enroll(key.jkt)
  const consents = pds.consents
  const revoked = pds.revoked
  const out = await call('oauth.credentials', { did: pds.did, relogin: { account: pds.handle, keyFile, scope: NEW } })
  assert.ifError(out.error)
  assert.equal(pds.consents, consents + 1, 'one sign-in with the key')
  assert.equal(pds.revoked, revoked, 'nothing revoked')
  assert.match((await saved(dir))[pds.did].tokenSet.scope, /transition:chat\.bsky/)
})
