import { tmpdir } from 'node:os'
import { test } from 'node:test'
import assert from 'node:assert/strict'
import http from 'node:http'
import type { AddressInfo } from 'node:net'
import { setFlagsFromString } from 'node:v8'
import { runInNewContext } from 'node:vm'
import { guardedFetch } from '../src/guard.ts'
import { Helper } from '../src/main.ts'
import { within } from '../src/within.ts'
import { stayAwake } from './awake.ts'

stayAwake()

setFlagsFromString('--expose_gc')
const gc = runInNewContext('gc') as () => void

// Waits for the signal without holding it, while memory is collected.
async function aborts(make: () => AbortSignal, limitMs: number) {
  const reason = new Promise<unknown>((done) => {
    const signal = make()
    signal.addEventListener('abort', () => done(signal.reason), { once: true })
  })
  const collecting = setInterval(gc, 10)
  try {
    return await Promise.race([reason, new Promise((done) => setTimeout(done, limitMs, 'never'))])
  } finally {
    clearInterval(collecting)
  }
}

test('the time limit comes, also when memory is collected while a read waits on it', async () => {
  const own = await aborts(() => within(150, within(60_000)), 3000)
  assert.equal((own as Error).name, 'TimeoutError')
  const parents = await aborts(() => within(60_000, within(150)), 3000)
  assert.equal((parents as Error).name, 'TimeoutError')
})

test('a parent aborted before or meanwhile aborts it, with its reason', async () => {
  assert.equal(within(60_000, AbortSignal.abort('gone')).reason, 'gone')
  const parent = new AbortController()
  const signal = within(60_000, undefined, parent.signal)
  assert.equal(signal.aborted, false)
  parent.abort('later')
  assert.equal(signal.reason, 'later')
})

test('a real request to a server that never answers ends at the limit', async () => {
  const server = http.createServer(() => {})
  await new Promise<void>((done) => server.listen(0, '127.0.0.1', done))
  const collecting = setInterval(gc, 10)
  try {
    const url = `http://127.0.0.1:${(server.address() as AddressInfo).port}`
    const asked = fetch(url, { signal: within(200, within(60_000)) }).then(() => 'answered', (e: Error) => e.name)
    assert.equal(await Promise.race([asked, new Promise((done) => setTimeout(done, 3000, 'never'))]), 'TimeoutError')
  } finally {
    clearInterval(collecting)
    server.closeAllConnections()
    server.close()
  }
})

// Every request goes through the helper's own fetch, most through the guard
// too, as an address or as a `Request` the OAuth client made.
test('every way the helper asks ends at its limit, before an answer and partway through one', async () => {
  const server = http.createServer((req, res) => {
    if (req.url === '/partway') res.writeHead(200, { 'content-type': 'application/json' }).write('{"a":')
  })
  await new Promise<void>((done) => server.listen(0, '127.0.0.1', done))
  const origin = `http://127.0.0.1:${(server.address() as AddressInfo).port}`
  const helper = new Helper(() => {}, globalThis.fetch)
  helper.init({ userAgent: 'at_mcp/test', allowHttp: true, stateDir: tmpdir() } as never)
  const own = helper.fetch!
  const ways = { own, guarded: guardedFetch(own, { allowPrivate: true }), trusted: guardedFetch(own, { allowPrivate: true, trusted: [origin] }) }
  // Rarely enough that a request is dropped after its answer has begun.
  const collecting = setInterval(gc, 60)
  try {
    const ended = Object.entries(ways).flatMap(([way, ask]) =>
      ['/silent', '/partway'].flatMap((path) =>
        [false, true, false, true, false, true, false, true].map(async (made) => {
          const asked = async () =>
            (await (made ? ask(new Request(origin + path, { signal: within(200) })) : ask(origin + path, { signal: within(200) }))).text()
          const end = await Promise.race([asked().then(() => 'answered', (e: Error) => e.name), new Promise((done) => setTimeout(done, 3000, 'never'))])
          assert.equal(end, 'TimeoutError', `${way} ${path} ${made ? 'Request' : 'address'}`)
        }),
      ),
    )
    await Promise.all(ended)
  } finally {
    clearInterval(collecting)
    server.closeAllConnections()
    server.close()
  }
})
