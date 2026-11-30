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

// A recording network that redirects /a to another allowed origin.
function crossOrigin(status = 307) {
  const asked: string[] = []
  const base = (async (input: RequestInfo | URL) => {
    const req = input as Request
    asked.push(req.url)
    if (req.url === 'https://pds.example/a') return redirect('https://other.example/b', status)
    return new Response('ok')
  }) as typeof globalThis.fetch
  return { fetch: guardedFetch(base, ['pds.example', 'other.example']), asked }
}

test('a credentialed request is never followed to another origin: the redirect comes back', async () => {
  for (const init of [
    { headers: { authorization: 'Bearer t' } },
    { headers: { dpop: 'proof' } },
    { headers: { cookie: 'a=b' } },
    { method: 'POST', body: '{"signed":true}' },
  ] as RequestInit[]) {
    const net = crossOrigin()
    const res = await net.fetch('https://pds.example/a', init)
    assert.equal(res.status, 307)
    assert.deepEqual(net.asked, ['https://pds.example/a'])
  }
})

test('an uncredentialed GET follows a redirect to another allowed origin', async () => {
  const net = crossOrigin(302)
  const res = await net.fetch('https://pds.example/a', { headers: { accept: 'x/y' } })
  assert.equal(await res.text(), 'ok')
  assert.deepEqual(net.asked, ['https://pds.example/a', 'https://other.example/b'])
})

test('a credentialed request follows a redirect within its own origin', async () => {
  let seen: Headers | undefined
  const base = (async (input: RequestInfo | URL) => {
    const req = input as Request
    if (req.url === 'https://pds.example/a') return redirect('/b', 307)
    seen = req.headers
    return new Response('ok')
  }) as typeof globalThis.fetch
  const res = await guardedFetch(base, ['pds.example'])('https://pds.example/a', { headers: { dpop: 'proof' } })
  assert.equal(await res.text(), 'ok')
  assert.equal(seen?.get('dpop'), 'proof')
})

// The same table as test/at_mcp/outbound_test.exs: a host is compared in one
// spelling. URLs read an internationalized name as its xn-- form and short or
// hex IPv4 as the address; at_mcp refuses those, which only fails closed.
test('a host is compared in one spelling', () => {
  const patterns = ['localhost', '127.0.0.1', '::1', 'xn--bcher-kva.example']
  for (const url of ['http://LOCALHOST/', 'http://localhost./', 'http://127.0.0.1/', 'http://[::1]/', 'http://[0:0::1]/', 'http://xn--bcher-kva.example/', 'http://bücher.example/']) {
    assert.ok(allowedHost(new URL(url).hostname, patterns), url)
  }
  assert.ok(!allowedHost(new URL('http://bücher.other/').hostname, patterns))
})

// No lookup for a refused host: Node's resolver is watched, with the same
// lookup of an allowed name as the watch's own check.
test('a refused host is never looked up', async () => {
  const dns = (await import('node:dns')).default
  const original = dns.lookup
  const looked: string[] = []
  ;(dns as any).lookup = (host: string, ...rest: unknown[]) => {
    looked.push(host)
    return (original as any)(host, ...rest)
  }
  try {
    const fetch = guardedFetch(globalThis.fetch, ['allowed-lookup.invalid'])
    await assert.rejects(fetch('http://refused-lookup.invalid/'), (e: any) => e.code === 'host_not_allowed')
    assert.deepEqual(looked.filter((h) => h.endsWith('lookup.invalid')), [])
    // The watch sees a lookup when the host is allowed: it fails (.invalid),
    // but it is made.
    await assert.rejects(fetch('http://allowed-lookup.invalid/'))
    assert.deepEqual(looked.filter((h) => h.endsWith('lookup.invalid')), ['allowed-lookup.invalid'])
  } finally {
    ;(dns as any).lookup = original
  }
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

test('a second init replaces the global guard instead of stacking another', async () => {
  const original = globalThis.fetch
  try {
    const helper = new Helper((() => {}) as never, network({}).fetch)
    helper.init({ stateDir: '/nonexistent', userAgent: 'at_mcp/test', allowedHosts: ['first.example'] })
    helper.init({ stateDir: '/nonexistent', userAgent: 'at_mcp/test', allowedHosts: ['second.example'] })
    // Stacked, the first list would still refuse it.
    await assert.rejects(globalThis.fetch('http://second.invalid/'), (e: any) => e.code === 'host_not_allowed')
    await assert.rejects(globalThis.fetch('http://first.example/'), (e: any) => e.code === 'host_not_allowed')
    await assert.rejects(globalThis.fetch('http://second.example:1/'), (e: any) => e.code !== 'host_not_allowed')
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
