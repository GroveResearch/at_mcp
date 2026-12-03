import { test } from 'node:test'
import assert from 'node:assert/strict'
import { mkdtemp } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { createHash } from 'node:crypto'
import { decodeJwt, decodeProtectedHeader, importJWK, jwtVerify, calculateJwkThumbprint, type JWK } from 'jose'
import { generateKey } from '../src/keys.ts'
import { rootCall } from '../src/rootcall.ts'

const URL_ = 'https://pds.example/xrpc/town.delve.agent.declarePrincipal'

test('signs the call with the key as root: wm+jwt for the origin, a DPoP proof with ath and the nonce', async () => {
  const dir = await mkdtemp(join(tmpdir(), 'rootcall-'))
  const keyFile = join(dir, 'key.json')
  await generateKey(keyFile)

  const seen: Array<{ headers: Headers; body: string }> = []
  const fetch = (async (_url: URL | string, init?: RequestInit) => {
    const headers = new Headers(init?.headers)
    seen.push({ headers, body: String(init?.body) })
    if (!decodeJwt(headers.get('dpop')!).nonce) {
      return new Response(JSON.stringify({ error: 'use_dpop_nonce' }), {
        status: 401,
        headers: { 'dpop-nonce': 'n-7', 'content-type': 'application/json' },
      })
    }
    return new Response(JSON.stringify({ did: 'did:plc:me', principal: 'did:plc:p' }), {
      status: 200,
      headers: { 'content-type': 'application/json' },
    })
  }) as typeof globalThis.fetch

  const answer = await rootCall(fetch, {
    keyFile,
    url: URL_,
    body: { principal: 'did:plc:p' },
    claims: { principal: 'did:plc:p' },
  })
  assert.equal(answer.status, 200)
  assert.deepEqual(answer.body, { did: 'did:plc:me', principal: 'did:plc:p' })
  assert.equal(seen.length, 2, 'once without the nonce, once with it')

  const { headers, body } = seen[1]
  assert.deepEqual(JSON.parse(body), { principal: 'did:plc:p' })
  const auth = headers.get('authorization')!
  assert.match(auth, /^DPoP /)
  const token = auth.slice(5)
  const proof = headers.get('dpop')!
  const jwk = decodeProtectedHeader(proof).jwk as JWK
  const claims = decodeJwt(proof)
  assert.equal(claims.htm, 'POST')
  assert.equal(claims.htu, URL_)
  assert.equal(claims.nonce, 'n-7')
  assert.equal(claims.ath, createHash('sha256').update(token).digest('base64url'))

  // The token is the key's own, for the PDS's origin, bound to the key.
  const { payload, protectedHeader } = await jwtVerify(token, await importJWK(jwk, 'ES256'))
  assert.equal(protectedHeader.typ, 'wm+jwt')
  assert.equal(payload.aud, 'https://pds.example')
  assert.equal((payload.cnf as { jkt: string }).jkt, await calculateJwkThumbprint(jwk, 'sha256'))
  // Bound to this call: its method and its principal, for 5 minutes.
  assert.equal(payload.lxm, 'town.delve.agent.declarePrincipal')
  assert.equal(payload.principal, 'did:plc:p')
  assert.equal(payload.exp, (payload.iat as number) + 300)
})

test('an http answer is handed back as it is; plain http is refused', async () => {
  const dir = await mkdtemp(join(tmpdir(), 'rootcall-'))
  const keyFile = join(dir, 'key.json')
  await generateKey(keyFile)
  const fetch = (async () =>
    new Response(JSON.stringify({ error: 'RootCredentialRequired', message: 'needs root' }), {
      status: 403,
      headers: { 'content-type': 'application/json' },
    })) as typeof globalThis.fetch

  const answer = await rootCall(fetch, { keyFile, url: URL_, body: {} })
  assert.equal(answer.status, 403)
  assert.deepEqual(answer.body, { error: 'RootCredentialRequired', message: 'needs root' })
  await assert.rejects(rootCall(fetch, { keyFile, url: 'http://pds.example/xrpc/x' }), /isn't https/)
})

test('each attempt mints a fresh token (no jti reused), htu leaves the query out, and redirects are refused', async () => {
  const dir = await mkdtemp(join(tmpdir(), 'rootcall-'))
  const keyFile = join(dir, 'key.json')
  await generateKey(keyFile)
  const tokens: string[] = []
  const inits: RequestInit[] = []
  const fetch = (async (_url: URL | string, init?: RequestInit) => {
    const headers = new Headers(init?.headers)
    inits.push(init!)
    tokens.push(headers.get('authorization')!.slice(5))
    const nonce = decodeJwt(headers.get('dpop')!).nonce
    return nonce
      ? new Response('{}', { status: 200, headers: { 'content-type': 'application/json' } })
      : new Response(JSON.stringify({ error: 'use_dpop_nonce' }), {
          status: 401,
          headers: { 'dpop-nonce': 'n', 'content-type': 'application/json' },
        })
  }) as typeof globalThis.fetch

  await rootCall(fetch, { keyFile, url: `${URL_}?x=1`, body: {} })
  assert.equal(tokens.length, 2)
  assert.notEqual(decodeJwt(tokens[0]).jti, decodeJwt(tokens[1]).jti)
  assert.ok(inits.every((i) => i.redirect === 'error'))
  const proof = new Headers(inits[1].headers).get('dpop')!
  assert.equal(decodeJwt(proof).htu, URL_)
})

test("the helper serves key.request: the call goes out through its own fetch, signed by the key", async () => {
  const { Helper } = await import('../src/main.ts')
  const dir = await mkdtemp(join(tmpdir(), 'rootcall-'))
  const keyFile = join(dir, 'key.json')
  await generateKey(keyFile)
  const seen: Request[] = []
  const helper = new Helper(
    () => {},
    (async (req: Request) => {
      seen.push(req)
      return new Response(JSON.stringify({ did: 'did:plc:me', principal: 'did:plc:p' }), {
        status: 200,
        headers: { 'content-type': 'application/json' },
      })
    }) as unknown as typeof globalThis.fetch,
  )
  const call = async (method: string, params: Record<string, unknown>) =>
    JSON.parse((await helper.handle(JSON.stringify({ jsonrpc: '2.0', id: 1, method, params })))!)
  await call('init', { stateDir: dir, userAgent: 'at_mcp/9.9.9' })

  const out = await call('key.request', {
    keyFile,
    url: URL_,
    body: { principal: 'did:plc:p' },
    claims: { principal: 'did:plc:p' },
  })
  assert.deepEqual(out.result, { status: 200, body: { did: 'did:plc:me', principal: 'did:plc:p' } })
  assert.equal(seen.length, 1)
  assert.equal(seen[0].url, URL_)
  assert.match(seen[0].headers.get('authorization')!, /^DPoP /)
  assert.equal(decodeJwt(seen[0].headers.get('authorization')!.slice(5)).principal, 'did:plc:p')
})
