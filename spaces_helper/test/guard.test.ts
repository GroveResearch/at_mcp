import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createServer } from 'node:http'
import { guardedFetch } from '../src/guard.ts'

// A local server: an answer, a redirect, and an answer larger than the cap.
async function server() {
  const s = createServer((req, res) => {
    if (req.url === '/redirect') {
      res.writeHead(302, { location: 'http://127.0.0.1:1/elsewhere' })
      return res.end()
    }
    if (req.url === '/big') {
      res.writeHead(200, { 'content-type': 'application/json' })
      return res.end('"' + 'x'.repeat(4096) + '"')
    }
    res.writeHead(200, { 'content-type': 'application/json' })
    res.end('{"ok":true}')
  })
  await new Promise<void>((r) => s.listen(0, '127.0.0.1', r))
  const port = (s.address() as { port: number }).port
  return { url: `http://127.0.0.1:${port}`, close: () => { s.closeAllConnections(); s.close() } }
}

test('a host a DID document names is refused over http, and at a private address', async () => {
  const srv = await server()
  try {
    const fetch = guardedFetch(globalThis.fetch)
    await assert.rejects(fetch(`${srv.url}/xrpc/x`))
    // https to a loopback address: the address is refused before any connection.
    await assert.rejects(fetch('https://127.0.0.1/xrpc/x'))
    await assert.rejects(fetch('https://10.0.0.1/xrpc/x'))
    await assert.rejects(fetch('https://[::1]/xrpc/x'))
    await assert.rejects(fetch('https://localhost/xrpc/x'))
  } finally {
    srv.close()
  }
})

test('on a test network or lane, http and private addresses answer; a redirect is never followed, and a big answer is cut off', async () => {
  const srv = await server()
  try {
    const fetch = guardedFetch(globalThis.fetch, { allowPrivate: true, maxAnswer: 1024 })
    const ok = await fetch(`${srv.url}/ok`)
    assert.deepEqual(await ok.json(), { ok: true })
    const redirected = await fetch(`${srv.url}/redirect`)
    assert.equal(redirected.status, 302)
    await assert.rejects(async () => (await fetch(`${srv.url}/big`)).text())
  } finally {
    srv.close()
  }
})

test("the helper's own fetch keeps the guard's dispatcher, so the check holds at connect time", async () => {
  // As main.ts builds it: a fetch that sets the user agent, then the guard.
  let passed: unknown
  const base = (async (_req: Request, init?: RequestInit & { dispatcher?: unknown }) => {
    passed = init?.dispatcher
    return new Response('{}', { status: 200 })
  }) as unknown as typeof globalThis.fetch
  const ua: typeof globalThis.fetch = (input, init) => {
    const req = new Request(input as RequestInfo, init)
    const pass: Record<string, unknown> = {}
    if (init?.redirect) pass.redirect = init.redirect
    const d = (init as { dispatcher?: unknown } | undefined)?.dispatcher
    if (d) pass.dispatcher = d
    return base(req, pass as RequestInit)
  }
  await guardedFetch(ua)('https://groups.atgrp.test-host.net/xrpc/x')
  assert.ok(passed, 'the dispatcher reached the underlying fetch')
})

test("on a lane that allows http, the operator's own origins (its group host, its PLC directory) are reached even when private, still without following a redirect", async () => {
  const srv = await server()
  try {
    const fetch = guardedFetch(globalThis.fetch, { trusted: [srv.url], allowPrivate: true })
    const ok = await fetch(`${srv.url}/ok`)
    assert.deepEqual(await ok.json(), { ok: true })
    assert.equal((await fetch(`${srv.url}/redirect`)).status, 302)
    // Another private address is refused only where http and private
    // addresses aren't allowed; this lane allows them.
  } finally {
    srv.close()
  }
})

test('an IPv4 address answered as IPv6 is judged and connected to as IPv4; NAT64 and private ones are refused', async () => {
  const { unmapAddress, unmappedLookupWith } = await import('../src/guard.ts')
  const { unicastLookupWrap } = await import('@atproto-labs/fetch-node')
  assert.deepEqual(unmapAddress('::ffff:64.23.191.107'), { address: '64.23.191.107', family: 4 })
  assert.deepEqual(unmapAddress('::8.8.8.8'), { address: '8.8.8.8', family: 4 })
  assert.deepEqual(unmapAddress('64:ff9b::808:808'), { address: '64:ff9b::808:808', family: 6 })
  assert.deepEqual(unmapAddress('2606:4700::1111'), { address: '2606:4700::1111', family: 6 })

  // The lane's resolver: the mapped AAAA first, then the A record.
  const answering = (addresses: { address: string; family: number }[]) =>
    ((_h: string, _o: unknown, cb: (e: null, a: unknown) => void) => cb(null, addresses)) as never
  const check = (addresses: { address: string; family: number }[]) =>
    new Promise<{ err: Error | null; address: unknown }>((resolve) =>
      unicastLookupWrap(unmappedLookupWith(answering(addresses)))('groups-b.groups.staging.delve.town', { all: true } as never, ((err: Error | null, address: unknown) =>
        resolve({ err, address })) as never),
    )

  const lane = await check([
    { address: '::ffff:64.23.191.107', family: 6 },
    { address: '64.23.191.107', family: 4 },
  ])
  assert.equal(lane.err, null)
  assert.deepEqual(lane.address, [{ address: '64.23.191.107', family: 4 }])

  for (const bad of ['::ffff:10.0.0.1', '::ffff:127.0.0.1', '64:ff9b::a00:1', '::ffff:0:808:808']) {
    const r = await check([{ address: bad, family: 6 }])
    assert.ok(r.err, `${bad} is refused`)
  }
})

// #473: a box whose DNS answers every name with a fake address in
// 198.18.0.0/15 (a transparent egress proxy, a sandbox, some VPNs).
const fakeIp = ((_h: string, _o: unknown, cb: (e: null, a: unknown) => void) =>
  cb(null, [{ address: '198.18.0.1', family: 4 }])) as never

test("the operator's own hosts are trusted by name: reached at a 198.18.x address, over https, with no redirect followed", async () => {
  const seen: { url: string; redirect?: string }[] = []
  const base = (async (input: RequestInfo | URL, init?: RequestInit) => {
    seen.push({ url: String(input instanceof Request ? input.url : input), redirect: init?.redirect })
    return new Response('{"ok":true}', { status: 200 })
  }) as typeof globalThis.fetch
  const own = new Set(['https://pds.delve.test', 'https://groups.delve.test', 'https://plc.delve.test'])
  const fetch = guardedFetch(base, { trusted: (origin) => own.has(origin), lookup: fakeIp })
  for (const origin of own) {
    const res = await fetch(`${origin}/xrpc/com.atproto.space.listSpaces`)
    assert.equal(res.status, 200, origin)
  }
  assert.deepEqual(seen.map((s) => s.redirect), ['manual', 'manual', 'manual'])
  // By name over https only: the same host over http is not trusted, and
  // the guard refuses http before anything is sent.
  await assert.rejects(fetch('http://pds.delve.test/xrpc/x'), (err: Error & { code?: string }) => err.code === 'host_refused')
  assert.equal(seen.length, 3)
})

test('every other host keeps the whole guard: one resolving to 198.18.x is refused, naming the host, with nothing sent', async () => {
  const fetch = guardedFetch(globalThis.fetch, { trusted: ['https://pds.delve.test'], lookup: fakeIp })
  // A group host or did:web document a DID document named.
  await assert.rejects(fetch('https://groups.someorg.org/xrpc/x'), (err: Error & { code?: string; failureClass?: string }) => {
    assert.equal(err.code, 'host_refused')
    assert.equal(err.failureClass, 'refused')
    assert.match(err.message, /groups\.someorg\.org/)
    assert.match(err.message, /non-unicast/)
    assert.match(err.message, /nothing was sent/)
    return true
  })
  await assert.rejects(fetch('https://did-web.someorg.org/.well-known/did.json'), (err: Error & { code?: string }) => err.code === 'host_refused')
  // A literal private address too.
  await assert.rejects(fetch('https://10.0.0.1/xrpc/x'), (err: Error & { code?: string }) => err.code === 'host_refused')
})

test("a refusal wrapped by a library's fetch error is still classified as the refusal it is", async () => {
  const { classify } = await import('../src/classify.ts')
  const fetch = guardedFetch(globalThis.fetch, { lookup: fakeIp })
  const refusal = await fetch('https://group.someorg.org/x').catch((e) => e)
  const wrapped = Object.assign(new Error('Unexpected fetchHandler() error'), { name: 'XrpcFetchError', cause: refusal })
  const out = classify(wrapped)
  assert.equal(out.data.class, 'refused')
  assert.equal(out.data.code, 'host_refused')
})

// A literal IPv6 host isn't looked up, so it is judged as written: the
// IPv4-compatible form of a private address is that private address.
test('a literal IPv4-compatible or other non-public IPv6 host is refused, with nothing sent', async () => {
  let sent = 0
  const counting = (async () => {
    sent++
    return new Response('', { status: 200 })
  }) as unknown as typeof globalThis.fetch
  const fetch = guardedFetch(counting)
  for (const url of ['https://[::7f00:1]/x', 'https://[::a9fe:a9fe]/x', 'https://[::a00:5]:8443/x', 'https://[2001:db8::1]/x', 'https://[fc00::1]/x']) {
    await assert.rejects(fetch(url), (err: Error & { code?: string }) => err.code === 'host_refused', url)
  }
  assert.equal(sent, 0)
  const { publicAddress } = await import('../src/guard.ts')
  assert.equal(publicAddress('2606:4700::1111'), true)
  assert.equal(publicAddress('::808:808'), true)
  assert.equal(publicAddress('::ffff:10.0.0.1'), false)
})

// #550: behind a proxy whose DNS answers every name in 198.18.0.0/15, a
// member's PDS does too. The PLC directory's own name tells such a box apart.
const answering = (names: Record<string, string>, asked: string[] = []) =>
  ((host: string, _o: unknown, cb: (e: Error | null, a?: unknown) => void) => {
    asked.push(host)
    const address = names[host] ?? names['*']
    return address ? cb(null, [{ address, family: 4 }]) : cb(Object.assign(new Error('ENOTFOUND'), { code: 'ENOTFOUND' }))
  }) as never

const answers = () => {
  const seen: string[] = []
  const base = (async (input: RequestInfo | URL) => {
    seen.push(String(input instanceof Request ? input.url : input))
    return new Response('{"ok":true}', { status: 200 })
  }) as typeof globalThis.fetch
  return { seen, base }
}

const isRefused = (err: Error & { code?: string }) => err.code === 'host_refused'

test("where the PLC directory's name also answers in 198.18.0.0/15, a member's PDS there is reached, over https by name only", async () => {
  const { seen, base } = answers()
  const fetch = guardedFetch(base, { lookup: answering({ '*': '198.18.0.7' }), fakeDnsProbe: 'plc.directory' })
  assert.equal((await fetch('https://pds.someorg.org/xrpc/x')).status, 200)
  assert.deepEqual(seen, ['https://pds.someorg.org/xrpc/x'])
  await assert.rejects(fetch('http://pds.someorg.org/xrpc/x'), isRefused)
  // A literal address is nobody's name, in the range or out of it. By a real
  // fetch: the connection refuses it.
  const real = guardedFetch(globalThis.fetch, { lookup: answering({ '*': '198.18.0.7' }), fakeDnsProbe: 'plc.directory' })
  for (const url of ['https://198.18.0.7/x', 'https://10.0.0.1/x', 'https://127.0.0.1/x', 'https://[::1]/x', 'https://[::ffff:198.18.0.7]/x']) {
    await assert.rejects(real(url), isRefused, url)
  }
  // Nor a name only an inside network answers for.
  for (const url of ['https://wiki.internal/x', 'https://WIKI.internal./x', 'https://wiki/x', 'https://nas.lan/x']) {
    await assert.rejects(real(url), isRefused, url)
  }
  assert.equal(seen.length, 1)
})

test('elsewhere a host answering in 198.18.0.0/15 is still refused, whatever it answers itself', async () => {
  for (const plc of ['104.16.0.1', undefined]) {
    const names: Record<string, string> = { 'evil.someorg.org': '198.18.0.7' }
    if (plc) names['plc.directory'] = plc
    // A real fetch: the refusal is the connection's own lookup's.
    const fetch = guardedFetch(globalThis.fetch, { lookup: answering(names), fakeDnsProbe: 'plc.directory' })
    await assert.rejects(fetch('https://evil.someorg.org/x'), isRefused)
  }
})

test('behind such a proxy every other private address is still refused', async () => {
  for (const address of ['10.0.0.1', '127.0.0.1', '169.254.169.254', '192.168.1.1']) {
    const fetch = guardedFetch(globalThis.fetch, { lookup: answering({ 'plc.directory': '198.18.0.1', 'x.someorg.org': address }), fakeDnsProbe: 'plc.directory' })
    await assert.rejects(fetch('https://x.someorg.org/x'), isRefused, address)
  }
})

test('a name that answers in the range when asked and elsewhere when connected to is refused', async () => {
  let n = 0
  const rebinding = ((host: string, _o: unknown, cb: (e: null, a: unknown) => void) =>
    cb(null, [{ address: host === 'plc.directory' || n++ === 0 ? '198.18.0.7' : '127.0.0.1', family: 4 }])) as never
  const fetch = guardedFetch(globalThis.fetch, { lookup: rebinding, fakeDnsProbe: 'plc.directory' })
  await assert.rejects(fetch('https://rebind.someorg.org/x'), isRefused)
  assert.equal(n, 2)
})
