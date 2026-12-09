import { test } from 'node:test'
import assert from 'node:assert/strict'
import { Secp256k1Keypair } from '@atproto/crypto'
import { MemoryBlockstore, Repo, WriteOpAction, getRecords } from '@atproto/repo'
import { verifiedRecord } from '../src/records.ts'

const did = 'did:plc:principal'
const collection = 'link.ident.endorsement'
const agent = 'did:plc:agent'

// A principal's repository holding its endorsement of the agent, and
// getRecord's CAR for a path in it, as the PDS serves it.
async function repository() {
  const key = await Secp256k1Keypair.create()
  const storage = new MemoryBlockstore()
  const repo = await Repo.create(storage, did, key, [
    {
      action: WriteOpAction.Create,
      collection,
      rkey: agent,
      record: { $type: collection, agent, createdAt: '2026-11-28T00:00:00.000Z' },
    },
  ])
  const car = async (rkey: string) => {
    const chunks: Uint8Array[] = []
    for await (const c of getRecords(storage, repo.cid, [{ collection, rkey }])) chunks.push(c)
    return Buffer.concat(chunks)
  }
  return { key, car }
}

// A real key, for the checks that come before any proof is read.
const VALID_KEY = 'did:key:zQ3shYaZhQnzB1vfSe2N7ww848jpAxCuEspvES9evSqDKiz4j'

const serving = (bytes: Uint8Array) =>
  (async () => new Response(bytes, { status: 200 })) as unknown as typeof fetch

const args = (signingKey: string, rkey = agent) => ({
  pds: 'https://pds.example',
  did,
  collection,
  rkey,
  signingKey,
})

test('a record its repository proves is taken, with what it says', async () => {
  const { key, car } = await repository()
  const got = await verifiedRecord(args(key.did()), false, serving(await car(agent)))
  assert.equal(got.found, true)
  assert.equal((got.record as { agent: string }).agent, agent)
})

test("a proof signed by another key than the DID document's is refused", async () => {
  const { car } = await repository()
  const other = await Secp256k1Keypair.create()
  await assert.rejects(verifiedRecord(args(other.did()), false, serving(await car(agent))), (e: { code: string }) => {
    assert.equal(e.code, 'ProofInvalid')
    return true
  })
})

test('a proof that the record is absent says so', async () => {
  const { key, car } = await repository()
  const got = await verifiedRecord(args(key.did(), 'did:plc:someone-else'), false, serving(await car('did:plc:someone-else')))
  assert.equal(got.found, false)
})

test('plain http is refused unless allowed', async () => {
  await assert.rejects(verifiedRecord({ ...args(VALID_KEY), pds: 'http://pds.example' }), (e: { code: string }) => e.code === 'InsecureService')
})

// A host that answers there is no repository (deleted, deactivated, taken
// down or suspended) has answered: there is no endorsement to be had, as
// for a missing record. Anything else it refuses stays a refusal.
test('a principal with no repository is a no, not a failure to read', async () => {
  const answering = (status: number, error: string) =>
    (async () => new Response(JSON.stringify({ error, message: error }), { status, headers: { 'content-type': 'application/json' } })) as unknown as typeof fetch
  for (const error of ['RecordNotFound', 'RepoNotFound', 'RepoDeactivated', 'RepoTakendown', 'RepoSuspended']) {
    assert.deepEqual(await verifiedRecord(args(VALID_KEY), false, answering(400, error)), { found: false }, error)
  }
  await assert.rejects(verifiedRecord(args(VALID_KEY), false, answering(400, 'InvalidRequest')), (e: { code: string }) => e.code === 'InvalidRequest')
})

// A principal whose DID document gives its key in the legacy form (the bare
// point, uncompressed, under EcdsaSecp256k1VerificationKey2019): getRecord's
// CAR for its endorsement, as its PDS served it, holds under the did:key
// at_mcp reads that key as, and not under the key taken as a Multikey.
test("an endorsement signed with a key its DID document gives in the legacy form holds under that key's did:key", async () => {
  const { readFile } = await import('node:fs/promises')
  const keys = JSON.parse(await readFile(new URL('../../test/fixtures/legacy_did_keys.json', import.meta.url), 'utf8'))
  const car = await readFile(new URL('./fixtures/legacy-key-endorsement.car', import.meta.url))
  const legacy = (signingKey: string) => ({
    pds: 'https://pds.example',
    did: keys.did,
    collection,
    rkey: keys.endorsement.agent,
    signingKey,
  })

  const got = await verifiedRecord(legacy(keys.secp256k1.did_key), false, serving(car))
  assert.equal(got.found, true)
  assert.equal((got.record as { agent: string }).agent, keys.endorsement.agent)

  // The bare point read as a Multikey: not a key the commit verifies under.
  await assert.rejects(verifiedRecord(legacy('did:key:' + keys.secp256k1.method.publicKeyMultibase), false, serving(car)))
})

// A key that isn't a point on its curve, or isn't a key at_mcp reads, can't
// check a proof: refused as unreadable before anything is sent, never as a
// proof that doesn't hold.
test("a signing key that isn't a point on its curve is unreadable, never a proof that doesn't hold", async () => {
  let fetched = 0
  const counting = (async () => {
    fetched++
    return new Response('', { status: 500 })
  }) as unknown as typeof fetch
  // VALID_KEY with its x moved off the curve, a key of another type, and none.
  const offCurve = 'did:key:zQ3shYaZhQnzB1vfSe2N7ww848jpAxCuEspvES9evSqDKiz4k'
  for (const key of [offCurve, 'did:key:z6MkhaXgBZDvotDkL5257faiztiGiC2QtKLGpbnnEGta2doK', 'did:key:x']) {
    await assert.rejects(verifiedRecord(args(key), false, counting), (e: { code: string }) => {
      assert.equal(e.code, 'KeyUnreadable', key)
      return true
    })
  }
  assert.equal(fetched, 0)
})

// record.verify reaches the PDS a principal's DID document names, which
// anyone can write: the helper sends it through the guard, so a private
// address is refused before any connection, as a refusal naming the host.
test("record.verify refuses a PDS at an address that isn't public, with no connection made", async () => {
  const { Helper } = await import('../src/main.ts')
  const { mkdtemp } = await import('node:fs/promises')
  const { tmpdir } = await import('node:os')
  const { join } = await import('node:path')
  const { createServer } = await import('node:net')
  // A listener on loopback: any connection the guard let through lands here.
  let connections = 0
  const server = createServer((socket) => {
    connections++
    socket.destroy()
  })
  await new Promise<void>((resolve) => server.listen(0, '127.0.0.1', resolve))
  const port = (server.address() as { port: number }).port
  try {
    const helper = new Helper(() => {})
    const stateDir = await mkdtemp(join(tmpdir(), 'spaces-records-'))
    helper.init({ stateDir, userAgent: 'at_mcp/9.9.9', plcDirectoryUrl: 'https://plc.example' } as never)

    for (const pds of [`https://127.0.0.1:${port}`, `https://[::ffff:127.0.0.1]:${port}`, 'https://10.0.0.5:8443']) {
      const out = JSON.parse(
        (await helper.handle(
          JSON.stringify({ jsonrpc: '2.0', id: 1, method: 'record.verify', params: { ...args(VALID_KEY), pds } }),
        ))!,
      )
      assert.equal(out.error?.data?.code, 'host_refused', pds)
      assert.equal(out.error?.data?.class, 'refused', pds)
    }
    assert.equal(connections, 0)
  } finally {
    server.close()
  }
})

// Before init there is no guard, so record.verify sends nothing at all.
test('record.verify before init fails closed, with no connection made', async () => {
  const { Helper } = await import('../src/main.ts')
  const { createServer } = await import('node:net')
  let connections = 0
  const server = createServer((socket) => {
    connections++
    socket.destroy()
  })
  await new Promise<void>((resolve) => server.listen(0, '127.0.0.1', resolve))
  const port = (server.address() as { port: number }).port
  try {
    const out = JSON.parse(
      (await new Helper(() => {}).handle(
        JSON.stringify({
          jsonrpc: '2.0',
          id: 1,
          method: 'record.verify',
          params: { ...args(VALID_KEY), pds: `https://127.0.0.1:${port}` },
        }),
      ))!,
    )
    assert.ok(out.error, 'refused')
    assert.equal(connections, 0)
  } finally {
    server.close()
  }
})
