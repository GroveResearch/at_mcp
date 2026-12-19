import { test } from 'node:test'
import assert from 'node:assert/strict'
import { listReaders, scopeRefused } from '../src/spaces.ts'

const reader = 'did:web:api.delve.town'

// A stand-in for a space's manager: its members, and what was put.
function manager(members: string[], putFails?: unknown) {
  const put: string[][] = []
  return {
    put,
    async *members() {
      for (const did of members) yield { did }
    },
    async putMembers(m: { did: string }[]) {
      if (putFails) throw putFails
      put.push(m.map((x) => x.did))
      members.push(...m.map((x) => x.did))
    },
  }
}

test('a new inbox lists the reader, putting only it', async () => {
  const m = manager([])
  assert.deepEqual(await listReaders(m, [reader], true, false), { readers: [reader], added: [reader], listed: [reader] })
  assert.deepEqual(m.put, [[reader]])
})

test('an inbox the account took the reader off is left as it is', async () => {
  const m = manager(['did:plc:friend'])
  assert.deepEqual(await listReaders(m, [reader], false, false), { readers: [reader], added: [], listed: [] })
  assert.deepEqual(m.put, [])
})

test('asked again after a scope refusal, only the missing reader is put, beside the members', async () => {
  const m = manager(['did:plc:friend'])
  const r = await listReaders(m, [reader], false, true)
  assert.deepEqual(r.added, [reader])
  assert.deepEqual(m.put, [[reader]])
})

test('a refusal for the scope says so; anything else is thrown, to be tried again', async () => {
  const refused = await listReaders(manager([], { error: 'ScopeMissing', message: 'missing scope' }), [reader], true, false)
  assert.equal(refused.readersRefused, 'missing scope')
  assert.deepEqual(refused.listed, [])
  await assert.rejects(listReaders(manager([], { error: 'InternalServerError', status: 500 }), [reader], true, false))
  await assert.rejects(listReaders(manager([], new Error('socket hang up')), [reader], true, false))
  assert.equal(scopeRefused({ error: 'InsufficientScope' }), true)
  // The live PDS's name for it (403).
  assert.equal(scopeRefused({ status: 403, error: 'ScopeMissingError' }), true)
  const live = await listReaders(
    manager([], { status: 403, error: 'ScopeMissingError', message: 'Missing required scope "space:org.atgrp.inbox?manage=update"' }),
    [reader], true, false,
  )
  assert.equal(live.readersRefused, 'Missing required scope "space:org.atgrp.inbox?manage=update"')
  assert.equal(scopeRefused({ status: 403, error: 'Forbidden' }), false)
})
