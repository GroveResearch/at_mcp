import { test } from 'node:test'
import assert from 'node:assert/strict'
import { agentCode, agentDecline, agentNotice, agentRequest, spaceTypes } from '../src/types.ts'

// The agent inbox's records as the town PDS writes them (agent-join.ts
// putInboxRecord: `$type` plus the record) and as at_mcp writes them. A
// space reads a record of a collection its type doesn't declare as invalid,
// and at_mcp leaves invalid records out: staging rd-20261204-1357-l7 found
// list_requests empty while requests were there.
const did = 'did:plc:ewvi7nxzyoun6zhxrhs64oiz'
const at = '2026-12-04T13:58:00.000Z'

test('the agent inbox declares each collection it holds', () => {
  assert.ok('town.delve.agent.inbox' in spaceTypes)
})

test('a join request as the PDS writes it, and a handOn with its candidate, are valid', () => {
  const join = { $type: 'town.delve.agent.request', kind: 'join', agent: did, code: 'ABCDEFGHJKMN', createdAt: at }
  assert.equal(agentRequest.safeParse(join).success, true)
  const handOn = { $type: 'town.delve.agent.request', kind: 'handOn', agent: did, candidate: did, note: 'yours now', createdAt: at }
  assert.equal(agentRequest.safeParse(handOn).success, true)
  // A kind the lexicon adds later is a known value, not an enum: still valid.
  assert.equal(agentRequest.safeParse({ ...join, kind: 'somethingNew' }).success, true)
  // A note past 300 graphemes isn't.
  assert.equal(agentRequest.safeParse({ ...join, note: 'a'.repeat(301) }).success, false)
})

test('a code, a decline and a notice as written are valid', () => {
  assert.equal(
    agentCode.safeParse({ $type: 'town.delve.agent.code', codeHash: 'x'.repeat(43), expiresAt: at, createdAt: at }).success,
    true,
  )
  assert.equal(agentDecline.safeParse({ $type: 'town.delve.agent.decline', agent: did, createdAt: at }).success, true)
  assert.equal(
    agentNotice.safeParse({ $type: 'town.delve.agent.notice', action: 'principalAdded', agent: did, actor: did, subject: did, createdAt: at })
      .success,
    true,
  )
})
