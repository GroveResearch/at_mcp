import { test } from 'node:test'
import assert from 'node:assert/strict'
import { DidError } from '@atproto/did'
import { classify } from '../src/main.ts'

// A DID its directory has no identity for (a made-up group, say) is the
// directory's answer: refused, never "try again". A directory that fails
// is still indeterminate.
test('a DID the directory has no identity for is refused; a failing directory is indeterminate', () => {
  // As the resolver throws it for a 404 from PLC: a did-fetch-error whose
  // cause is the directory's response.
  const answered404 = Object.assign(new Error('Not Found'), { response: { status: 404 } })
  const missing = classify(new DidError('did:plc:aaaaaaaaaaaaaaaaaaaaaaaa', 'DID not found', 'did-fetch-error', 404, answered404))
  assert.equal(missing.data.class, 'refused')
  assert.equal(missing.data.code, 'DidNotFound')
  assert.match(missing.message, /did:plc:aaaaaaaaaaaaaaaaaaaaaaaa has no identity/)

  const down = classify(new DidError('did:plc:b', 'PLC is down', 'did-fetch-error', 502, Object.assign(new Error('Bad Gateway'), { response: { status: 503 } })))
  assert.equal(down.data.class, 'indeterminate')

  // No answer at all (the resolver's FetchError, status 400): not a no.
  const unreached = classify(new DidError('did:plc:c', 'fetch failed', 'did-fetch-error', 400, new Error('ECONNREFUSED')))
  assert.equal(unreached.data.class, 'indeterminate')

  assert.equal(classify(new DidError('did:nope:x', 'Unsupported DID method', 'did-method-invalid', 400)).data.class, 'refused')

  assert.equal(classify(new Error('socket hang up')).data.class, 'indeterminate')
})
