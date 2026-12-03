import { test } from 'node:test'
import assert from 'node:assert/strict'
import { Spaces, movedAnswer, pdsOf } from '../src/spaces.ts'

// A Spaces whose space clients and DID documents a test gives: each client
// answers for the host the group's document names when it is opened.
function spacesWith(hosts: string[], answer: (host: string) => unknown) {
  const s = new Spaces({ stateDir: '/tmp', fetch: globalThis.fetch, inboxReaders: [] }, {} as never)
  let doc = 0
  const resolved: boolean[] = []
  ;(s as unknown as { didResolver: unknown }).didResolver = {
    resolve: async (did: string, opts?: { noCache?: boolean }) => {
      resolved.push(!!opts?.noCache)
      if (opts?.noCache) doc = Math.min(doc + 1, hosts.length - 1)
      return { id: did, service: [{ id: '#atproto_pds', type: 'AtprotoPersonalDataServer', serviceEndpoint: hosts[doc] + '/' }] }
    },
  }
  const opened: string[] = []
  s.open = (async () => {
    const host = hosts[doc]
    opened.push(host)
    return {
      getRecord: async () => {
        const out = answer(host)
        if (out instanceof Error) throw out
        return { body: out }
      },
    }
  }) as never
  return { s, opened, resolved }
}

const gone = () => Object.assign(new Error('space not found'), { status: 400, error: 'SpaceNotFound' })
const space = 'at:space/did:plc:groupxxxxxxxxxxxxxxxxxxx/town.delve.space.feed/general'

test('a space whose host says it is gone is read again at the host its DID document now names, once', async () => {
  const { s, opened, resolved } = spacesWith(['https://a.test', 'https://b.test'], (host) =>
    host === 'https://a.test' ? gone() : { value: { text: 'moved' } },
  )
  const got = await s.getRecord('did:plc:me', space, 'town.delve.feed.post', '3k1', 'did:plc:me')
  assert.deepEqual(got, { value: { text: 'moved' } })
  assert.deepEqual(opened, ['https://a.test', 'https://b.test'])
  assert.deepEqual(resolved, [false, true])
})

test('a host that refuses for another reason, or names the same host again, is not asked twice', async () => {
  const forbidden = Object.assign(new Error('no'), { status: 403, error: 'Forbidden' })
  const one = spacesWith(['https://a.test', 'https://b.test'], () => forbidden)
  await assert.rejects(one.s.getRecord('did:plc:me', space, 'c', 'r'), /no/)
  assert.deepEqual(one.opened, ['https://a.test'])

  const same = spacesWith(['https://a.test'], () => gone())
  await assert.rejects(same.s.getRecord('did:plc:me', space, 'c', 'r'), /space not found/)
  assert.deepEqual(same.opened, ['https://a.test'])
})

test('the answers that say a space moved, and a DID document host as an origin', () => {
  assert.ok(movedAnswer(gone()))
  // group-host's answer at the old host once `group move` deactivated it there.
  assert.ok(movedAnswer(Object.assign(new Error('repo deactivated'), { status: 400, error: 'RepoDeactivated' })))
  assert.ok(movedAnswer(Object.assign(new Error('x'), { status: 400, error: 'RepoTakendown' })))
  assert.ok(movedAnswer(Object.assign(new Error('x'), { status: 404, error: 'NotFound' })))
  assert.ok(movedAnswer(Object.assign(new TypeError('fetch failed'), { cause: { code: 'ECONNREFUSED' } })))
  assert.ok(!movedAnswer(Object.assign(new Error('x'), { status: 403, error: 'Forbidden' })))
  assert.ok(!movedAnswer(Object.assign(new TypeError('fetch failed'), { cause: { code: 'ECONNRESET' } })))
  assert.equal(pdsOf('did:plc:g', { service: [{ id: 'did:plc:g#atproto_pds', serviceEndpoint: 'https://h.test/x/' }] }), 'https://h.test')
  assert.equal(pdsOf('did:plc:g', { service: [] }), undefined)
})
