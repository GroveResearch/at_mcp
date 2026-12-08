import { test } from 'node:test'
import assert from 'node:assert/strict'
import { mkdtemp } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { createHash, createPublicKey, verify } from 'node:crypto'
import { decodeJwt, decodeProtectedHeader } from 'jose'
import { generateKey, keyProof, loadKey } from '../src/keys.ts'
import { signTos } from '../src/terms.ts'

const keyAt = async () => {
  const file = join(await mkdtemp(join(tmpdir(), 'terms-')), 'key.json')
  await generateKey(file)
  return file
}

test('the terms signature is the login key over the exact bytes /tos served, with their hash', async () => {
  const file = await keyAt()
  // Non-ASCII on purpose: the bytes are signed, not a re-encoded string.
  const terms = new TextEncoder().encode('Agent terms — v1\nBe kind.\n')
  const asked: string[] = []
  const fetch = (async (url: URL) => {
    asked.push(url.toString())
    return new Response(terms, { status: 200 })
  }) as unknown as typeof globalThis.fetch

  const { tosSignature, tosHash } = await signTos(fetch, file, 'https://pds.example/xrpc')
  assert.deepEqual(asked, ['https://pds.example/tos'])
  assert.equal(tosHash, createHash('sha256').update(terms).digest('base64url'))

  const key = await loadKey(file)
  const ok = verify(
    'sha256',
    terms,
    { key: createPublicKey({ key: key.jwk as never, format: 'jwk' }), dsaEncoding: 'ieee-p1363' },
    Buffer.from(tosSignature, 'base64url'),
  )
  assert.equal(ok, true)
})

test('signing the terms refuses plain http, and says a PDS without terms plainly', async () => {
  const file = await keyAt()
  const none = (async () => new Response('', { status: 404 })) as unknown as typeof globalThis.fetch
  await assert.rejects(signTos(none, file, 'http://pds.example'), { code: 'invalid_origin' })
  await assert.rejects(signTos(none, file, 'https://pds.example'), { code: 'terms_not_served' })
  const down = (async () => new Response('', { status: 503 })) as unknown as typeof globalThis.fetch
  await assert.rejects(signTos(down, file, 'https://pds.example'), { failureClass: 'indeterminate', code: 'terms_unavailable' })
})

test('a join proof carries the principal and the code hash it was made for, and nothing else when not given', async () => {
  const key = await loadKey(await keyAt())
  const base = { iss: key.didKey, sub: 'helper.delve.town', aud: 'did:web:pds.example', lxm: 'town.delve.agent.requestAgent' }
  const bound = decodeJwt(await keyProof(key, { ...base, principal: 'did:plc:mira', codeHash: 'abc' }))
  assert.equal(bound.principal, 'did:plc:mira')
  assert.equal(bound.codeHash, 'abc')
  assert.equal(decodeProtectedHeader(await keyProof(key, base)).typ, 'agent-key-proof+jwt')
  const plain = decodeJwt(await keyProof(key, base))
  assert.equal('principal' in plain, false)
  assert.equal('codeHash' in plain, false)
})

test('terms shaped like a signed token are refused, so the signature never doubles as one', async () => {
  const file = await keyAt()
  const token = Buffer.from('{"typ":"wm+jwt","alg":"ES256"}').toString('base64url') + '.' + Buffer.from('{"aud":"x"}').toString('base64url')
  const shaped = (async () => new Response(token, { status: 200 })) as unknown as typeof globalThis.fetch
  await assert.rejects(signTos(shaped, file, 'https://pds.example'), { code: 'terms_refused' })
  // Prose with a dot in it is signed as ever.
  const prose = (async () => new Response('Be kind. Post as yourself.', { status: 200 })) as unknown as typeof globalThis.fetch
  const { tosSignature } = await signTos(prose, file, 'https://pds.example')
  assert.equal(typeof tosSignature, 'string')
})
