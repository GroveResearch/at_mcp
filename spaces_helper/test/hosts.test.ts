import { test } from 'node:test'
import assert from 'node:assert/strict'
import { allowedHost, guardedFetch } from '../src/hosts.ts'
import { Helper } from '../src/main.ts'

// A network that answers from a table and records every URL it was asked
// for, so a test sees what reached it.
function network(routes: Record<string, () => Response>) {
  const asked: string[] = []
  const fetch = (async (input: RequestInfo | URL) => {
    const url = input instanceof Request ? input.url : String(input)
    asked.push(url)
    const route = routes[url]
    if (!route) throw new TypeError(`fetch failed: no route to ${url}`)
    return route()
  }) as typeof globalThis.fetch
  return { fetch, asked }
}

const redirect = (location: string, status = 302) =>
  new Response(null, { status, headers: { location } })

test('a pattern names a host exactly, or the hosts below a domain', () => {
  const patterns = ['localhost', '127.0.0.1', '*.groups.example']
  assert.ok(allowedHost('LOCALHOST', patterns))
  assert.ok(allowedHost('127.0.0.1', patterns))
  assert.ok(allowedHost('a.groups.example', patterns))
  assert.ok(allowedHost('a.b.groups.example.', patterns))
  assert.ok(!allowedHost('groups.example', patterns))
  assert.ok(!allowedHost('evilgroups.example', patterns))
  assert.ok(!allowedHost('localhost.example', patterns))
})

test('an allowed host is reached; any other is refused before it is asked for', async () => {
  const net = network({ 'https://pds.example/xrpc/x': () => new Response('ok') })
  const fetch = guardedFetch(net.fetch, ['pds.example'])

  assert.equal(await (await fetch('https://pds.example/xrpc/x')).text(), 'ok')
  await assert.rejects(fetch('https://blocked.invalid/xrpc/x'), (e: any) => {
    assert.equal(e.code, 'host_not_allowed')
    assert.equal(e.failureClass, 'refused')
    assert.match(e.message, /"blocked\.invalid"/)
    assert.match(e.message, /AT_MCP_ALLOWED_HOSTS/)
    return true
  })
  assert.deepEqual(net.asked, ['https://pds.example/xrpc/x'])
})

test('each redirect is checked before it is followed', async () => {
  const net = network({
    'https://pds.example/a': () => redirect('/b'),
    'https://pds.example/b': () => redirect('https://blocked.invalid/c'),
  })
  const fetch = guardedFetch(net.fetch, ['pds.example'])

  await assert.rejects(fetch('https://pds.example/a'), (e: any) => e.code === 'host_not_allowed')
  assert.deepEqual(net.asked, ['https://pds.example/a', 'https://pds.example/b'])
})

test('a followed redirect to another allowed origin drops the credentials, as fetch does', async () => {
  let seen: Headers | undefined
  const asked: string[] = []
  const base = (async (input: RequestInfo | URL) => {
    const req = input as Request
    asked.push(req.url)
    if (req.url === 'https://pds.example/a') return redirect('https://other.example/b', 307)
    seen = req.headers
    return new Response('ok')
  }) as typeof globalThis.fetch
  const fetch = guardedFetch(base, ['*.example', 'pds.example'])

  const res = await fetch('https://pds.example/a', { headers: { authorization: 'Bearer t', accept: 'x/y' } })
  assert.equal(await res.text(), 'ok')
  assert.deepEqual(asked, ['https://pds.example/a', 'https://other.example/b'])
  assert.equal(seen?.get('authorization'), null)
  assert.equal(seen?.get('accept'), 'x/y')
})

test('a redirect the caller follows itself is left to it, and checked when it fetches it', async () => {
  const net = network({ 'https://pds.example/a': () => redirect('https://blocked.invalid/b') })
  const fetch = guardedFetch(net.fetch, ['pds.example'])

  const res = await fetch('https://pds.example/a', { redirect: 'manual' })
  assert.equal(res.status, 302)
  await assert.rejects(fetch(res.headers.get('location')!), (e: any) => e.code === 'host_not_allowed')
})

test('the helper checks every request, its global fetch included, once init gives it the list', async () => {
  const net = network({ 'https://pds.example/x': () => new Response('ok') })
  const original = globalThis.fetch
  try {
    const helper = new Helper((() => {}) as never, net.fetch)
    helper.init({ stateDir: '/nonexistent', userAgent: 'at_mcp/test', allowedHosts: ['pds.example'] })

    assert.equal(await (await helper.fetch!('https://pds.example/x')).text(), 'ok')
    await assert.rejects(helper.fetch!('https://blocked.invalid/x'), (e: any) => e.code === 'host_not_allowed')
    await assert.rejects(globalThis.fetch('https://blocked.invalid/x'), (e: any) => e.code === 'host_not_allowed')
    assert.deepEqual(net.asked, ['https://pds.example/x'])
  } finally {
    globalThis.fetch = original
  }
})

test('without the list, the helper leaves every request and the global fetch as they were', async () => {
  const net = network({ 'https://anywhere.example/x': () => new Response('ok') })
  const original = globalThis.fetch
  const helper = new Helper((() => {}) as never, net.fetch)
  helper.init({ stateDir: '/nonexistent', userAgent: 'at_mcp/test' })

  assert.equal(await (await helper.fetch!('https://anywhere.example/x')).text(), 'ok')
  assert.equal(globalThis.fetch, original)
})
