import { test } from 'node:test'
import assert from 'node:assert/strict'
import { mkdtemp } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { createHash, createPublicKey, verify } from 'node:crypto'
import { decodeJwt, decodeProtectedHeader, jwtVerify, importJWK, type JWK } from 'jose'
import { generateKey } from '../src/keys.ts'
import { signup } from '../src/welcome.ts'
import { HelperError } from '../src/errors.ts'

const TERMS = 'Delvetown terms, plain text.\nÜnïcödé kept as bytes.\n'
const ORIGIN = 'https://pds.example'

type Seen = { url: string; method: string; dpop?: string; body?: Record<string, unknown> }

// The service as delvetown-atproto#447 describes it: /tos, then /signup with
// a nonce asked for once; `answer` decides the rest.
function service(answer: (body: Record<string, unknown>, dpop: string) => Response) {
  const seen: Seen[] = []
  const fetch = (async (input: URL | string, init?: RequestInit) => {
    const url = String(input)
    const headers = new Headers(init?.headers)
    if (url === `${ORIGIN}/tos`) {
      seen.push({ url, method: 'GET' })
      return new Response(Buffer.from(TERMS, 'utf8'), { headers: { 'content-type': 'text/plain; charset=utf-8' } })
    }
    const body = JSON.parse(String(init?.body ?? '{}'))
    const dpop = headers.get('dpop') ?? ''
    seen.push({ url, method: String(init?.method), dpop, body })
    if (!decodeJwt(dpop).nonce) {
      return new Response(JSON.stringify({ error: 'use_dpop_nonce', message: 'nonce' }), {
        status: 400,
        headers: { 'dpop-nonce': 'n-1', 'content-type': 'application/json' },
      })
    }
    return answer(body, dpop)
  }) as typeof globalThis.fetch
  return { fetch, seen }
}

const json = (status: number, body: unknown, headers: Record<string, string> = {}) =>
  new Response(JSON.stringify(body), { status, headers: { 'content-type': 'application/json', ...headers } })

async function keyFile() {
  const dir = await mkdtemp(join(tmpdir(), 'welcome-'))
  const file = join(dir, 'key.json')
  await generateKey(file)
  return file
}

test('signs up with the terms signed, a token bound to them, and a nonce-carrying DPoP proof', async () => {
  const file = await keyFile()
  const svc = service(() => json(200, { access_token: 'x', token_type: 'DPoP', did: 'did:plc:new', handle: 'a-1.example' }))

  const signed = await signup(svc.fetch, {
    origin: ORIGIN,
    keyFile: file,
    ref: `${ORIGIN}/welcome#invite-abc`,
    handle: 'scout.example',
  })

  const hash = createHash('sha256').update(Buffer.from(TERMS, 'utf8')).digest('base64url')
  assert.equal(signed.did, 'did:plc:new')
  assert.equal(signed.handle, 'a-1.example')
  assert.equal(signed.tosHash, hash)

  const posts = svc.seen.filter((s) => s.method === 'POST')
  assert.equal(posts.length, 2, 'once without a nonce, once with it')
  const { dpop, body } = posts[1]
  const header = decodeProtectedHeader(dpop!)
  const claims = decodeJwt(dpop!)
  assert.equal(header.typ, 'dpop+jwt')
  assert.equal(claims.htm, 'POST')
  assert.equal(claims.htu, `${ORIGIN}/signup`)
  assert.equal(claims.nonce, 'n-1')
  assert.equal(claims.ath, undefined)

  // The body: the terms' bytes signed by the proof's key, the token bound to
  // the key and the terms, the entry URL verbatim, the handle.
  const jwk = header.jwk as JWK
  const pub = createPublicKey({ key: jwk as never, format: 'jwk' })
  const sig = Buffer.from(String(body!.tos_signature), 'base64url')
  assert.equal(sig.length, 64, 'raw r||s')
  assert.ok(verify('sha256', Buffer.from(TERMS, 'utf8'), { key: pub, dsaEncoding: 'ieee-p1363' }, sig))
  const { payload, protectedHeader } = await jwtVerify(String(body!.access_token), await importJWK(jwk, 'ES256'))
  assert.equal(protectedHeader.typ, 'wm+jwt')
  assert.equal(payload.aud, ORIGIN)
  assert.equal(payload.tos_hash, hash)
  assert.ok((payload.cnf as { jkt: string }).jkt)
  assert.equal(body!.ref, `${ORIGIN}/welcome#invite-abc`)
  assert.equal(body!.handle, 'scout.example')
  assert.equal(body!.inviteCode, undefined)
})

test('re-consent sends no ref and no handle', async () => {
  const file = await keyFile()
  const svc = service(() => json(200, { did: 'did:plc:new', handle: 'a-1.example' }))
  await signup(svc.fetch, { origin: ORIGIN, keyFile: file, ref: `${ORIGIN}/welcome#x`, handle: 'h.example', reconsent: true })
  const body = svc.seen.filter((s) => s.method === 'POST')[1].body!
  assert.equal(body.ref, undefined)
  assert.equal(body.handle, undefined)
})

test("each refusal keeps the service's error name; a 5xx is unknown, a closed signup a refusal", async () => {
  const file = await keyFile()
  const cases: Array<[Response, string, string]> = [
    [json(400, { error: 'InvalidInviteCode', message: 'bad code' }), 'InvalidInviteCode', 'refused'],
    [json(400, { error: 'HandleNotAvailable', message: 'taken' }), 'HandleNotAvailable', 'refused'],
    [json(401, { error: 'tos_changed', message: 'read /tos again' }), 'tos_changed', 'refused'],
    [json(403, { error: 'KeyRevoked', message: 'revoked' }), 'KeyRevoked', 'refused'],
    [json(429, { error: 'RateLimitExceeded', message: 'slow' }, { 'retry-after': '30' }), 'RateLimitExceeded', 'refused'],
    [json(503, { error: 'SignupsClosed', message: 'closed' }), 'SignupsClosed', 'refused'],
    [json(504, { error: 'UpstreamTimeout', message: 'plc' }), 'UpstreamTimeout', 'indeterminate'],
    [json(404, {}), 'signup_not_served', 'refused'],
  ]
  for (const [res, code, cls] of cases) {
    const svc = service(() => res.clone())
    await assert.rejects(signup(svc.fetch, { origin: ORIGIN, keyFile: file, ref: `${ORIGIN}/welcome#x` }), (err: HelperError) => {
      assert.equal(err.code, code)
      assert.equal(err.failureClass, cls)
      return true
    })
  }
})

test('refuses a plain-http origin unless http is allowed', async () => {
  const file = await keyFile()
  const svc = service(() => json(200, {}))
  await assert.rejects(signup(svc.fetch, { origin: 'http://pds.example', keyFile: file }), /isn't https/)
  assert.equal(svc.seen.length, 0)
})
