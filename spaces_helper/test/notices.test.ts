import { test } from 'node:test'
import assert from 'node:assert/strict'
import { mkdtempSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { Helper } from '../src/main.ts'

const names = ['deprecation', 'sunset', 'delvetown-notice', 'link']

// A helper whose every request is answered by `answer`, with a method that
// makes the requests it is asked for: what at_mcp's own methods do through
// the same fetch.
async function helperWith(answer: (url: string) => Response) {
  const helper = new Helper(() => {}, (async (input: RequestInfo) => answer(new Request(input).url)) as typeof fetch)
  const init = await helper.handle(
    JSON.stringify({ id: 0, method: 'init', params: { stateDir: mkdtempSync(join(tmpdir(), 'notices-')), userAgent: 'at_mcp/test', noticeHeaders: names } }),
  )
  assert.ok(JSON.parse(init!).result)
  helper.methods['test.get'] = async (p) => {
    for (const url of p.urls as string[]) await helper.fetch!(url)
    if (p.fail) throw new Error('after the requests')
    return { ok: true }
  }
  return helper
}

const call = async (helper: Helper, id: number, params: Record<string, unknown>) =>
  JSON.parse((await helper.handle(JSON.stringify({ id, method: 'test.get', params })))!)

const old = (url: string) =>
  url.includes('/xrpc/town.delve.old')
    ? new Response('{}', {
        headers: {
          deprecation: '@1765670400',
          sunset: 'Wed, 13 Jan 2027 00:00:00 GMT',
          'delvetown-notice': 'This route goes away; see https://delve.town/notice',
          link: '<https://delve.town/notice>; rel="deprecation"',
        },
      })
    : new Response('{}')

test("a call's answer carries the notice headers its requests got, by the names at_mcp gave", async () => {
  const helper = await helperWith(old)
  const answer = await call(helper, 1, { urls: ['https://pds.example/xrpc/town.delve.old', 'https://pds.example/xrpc/com.atproto.ok'] })
  assert.deepEqual(answer.result, { ok: true })
  assert.deepEqual(answer.notices, [
    {
      url: 'https://pds.example/xrpc/town.delve.old',
      headers: {
        deprecation: '@1765670400',
        sunset: 'Wed, 13 Jan 2027 00:00:00 GMT',
        'delvetown-notice': 'This route goes away; see https://delve.town/notice',
        link: '<https://delve.town/notice>; rel="deprecation"',
      },
    },
  ])
})

test('an answer with no notice headers carries no notices', async () => {
  const helper = await helperWith(old)
  const answer = await call(helper, 2, { urls: ['https://pds.example/xrpc/com.atproto.ok'] })
  assert.equal('notices' in answer, false)
})

test('a call that fails after its requests still hands back their notices', async () => {
  const helper = await helperWith(old)
  const answer = await call(helper, 3, { urls: ['https://pds.example/xrpc/town.delve.old'], fail: true })
  assert.ok(answer.error)
  assert.equal(answer.notices.length, 1)
})

test('calls running at once each get only the notices of their own requests', async () => {
  const helper = await helperWith(old)
  const [a, b] = await Promise.all([
    call(helper, 4, { urls: ['https://pds.example/xrpc/com.atproto.ok', 'https://pds.example/xrpc/com.atproto.ok'] }),
    call(helper, 5, { urls: ['https://pds.example/xrpc/town.delve.old'] }),
  ])
  assert.equal('notices' in a, false)
  assert.equal(b.notices.length, 1)
})

test('a helper given no header names reads none', async () => {
  const helper = new Helper(() => {}, (async (input: RequestInfo) => old(new Request(input).url)) as typeof fetch)
  await helper.handle(JSON.stringify({ id: 0, method: 'init', params: { stateDir: mkdtempSync(join(tmpdir(), 'notices-')), userAgent: 'at_mcp/test' } }))
  helper.methods['test.get'] = async () => (await helper.fetch!('https://pds.example/xrpc/town.delve.old')).status
  const answer = JSON.parse((await helper.handle(JSON.stringify({ id: 6, method: 'test.get', params: {} })))!)
  assert.equal('notices' in answer, false)
})

test("a redirected answer's notice is filed under the server that answered", async () => {
  const helper = new Helper(() => {}, (async () => {
    const res = old('https://pds.example/xrpc/town.delve.old')
    Object.defineProperty(res, 'redirected', { value: true })
    Object.defineProperty(res, 'url', { value: 'https://entryway.example/xrpc/town.delve.old' })
    return res
  }) as typeof fetch)
  await helper.handle(
    JSON.stringify({ id: 0, method: 'init', params: { stateDir: mkdtempSync(join(tmpdir(), 'notices-')), userAgent: 'at_mcp/test', noticeHeaders: names } }),
  )
  helper.methods['test.get'] = async () => (await helper.fetch!('https://pds.example/xrpc/town.delve.old')).status
  const answer = JSON.parse((await helper.handle(JSON.stringify({ id: 7, method: 'test.get', params: {} })))!)
  assert.equal(answer.notices[0].url, 'https://entryway.example/xrpc/town.delve.old')
})
