import { test } from 'node:test'
import assert from 'node:assert/strict'
import { chmodSync, mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { appendPrivate, fsOps, line, logged } from '../src/requestlog.ts'

test('a request line has method, host, NSID and status, never the query', () => {
  const l = line({ method: 'POST', url: 'https://pds.example/xrpc/com.atproto.space.createRecord?code=SECRET' }, 1000, 1012, 200)
  assert.equal(l.actor, 'spaces_helper')
  assert.equal(l.nsid, 'com.atproto.space.createRecord')
  assert.equal(l.host, 'pds.example')
  assert.equal(l.status, 200)
  assert.equal(l.ms, 12)
  assert.equal(l.url, 'https://pds.example/xrpc/com.atproto.space.createRecord')
  assert.doesNotMatch(JSON.stringify(l), /SECRET/)
})

test('a logged fetch writes one line, and a failed one says how it failed', async () => {
  const file = join(mkdtempSync(join(tmpdir(), 'reqlog-')), 'log.jsonl')
  const req = new Request('https://pds.example/oauth/authorize?request_uri=SECRET', { headers: { authorization: 'DPoP SECRET' } })
  await logged(file, req, Promise.resolve(new Response('', { status: 302 })))
  await assert.rejects(logged(file, req, Promise.reject(new TypeError('fetch failed'))))
  const lines = readFileSync(file, 'utf8').trim().split('\n').map((x) => JSON.parse(x))
  assert.equal(lines.length, 2)
  assert.equal(lines[0].path, '/oauth/authorize')
  assert.equal(lines[0].status, 302)
  assert.equal(lines[1].failed, 'TypeError')
  assert.doesNotMatch(readFileSync(file, 'utf8'), /SECRET/)
})

test('a log moved or deleted is made again 0600, and a looser one narrowed, before a write', async () => {
  const file = join(mkdtempSync(join(tmpdir(), 'reqlog-')), 'log.jsonl')
  const req = new Request('https://pds.example/xrpc/com.example.ping')
  await logged(file, req, Promise.resolve(new Response('', { status: 200 })))
  rmSync(file)
  await logged(file, req, Promise.resolve(new Response('', { status: 200 })))
  assert.equal(statSync(file).mode & 0o777, 0o600)
  chmodSync(file, 0o644)
  await logged(file, req, Promise.resolve(new Response('', { status: 200 })))
  assert.equal(statSync(file).mode & 0o777, 0o600)
})

test('a line is written only once the open file is 0600: a chmod that fails writes nothing', () => {
  const file = join(mkdtempSync(join(tmpdir(), 'reqlog-')), 'log.jsonl')
  writeFileSync(file, '')
  chmodSync(file, 0o644)
  const real = fsOps.fchmodSync
  try {
    fsOps.fchmodSync = () => {
      throw new Error('EPERM')
    }
    assert.equal(appendPrivate(file, 'line\n'), false)
    assert.equal(readFileSync(file, 'utf8'), '')
    // A chmod that does nothing is caught on the open file itself.
    fsOps.fchmodSync = () => {}
    assert.equal(appendPrivate(file, 'line\n'), false)
    assert.equal(readFileSync(file, 'utf8'), '')
  } finally {
    fsOps.fchmodSync = real
  }
  assert.equal(appendPrivate(file, 'line\n'), true)
  assert.equal(readFileSync(file, 'utf8'), 'line\n')
  assert.equal(statSync(file).mode & 0o777, 0o600)
})
