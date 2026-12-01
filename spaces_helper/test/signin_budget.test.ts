import { test } from 'node:test'
import assert from 'node:assert/strict'
import { SignInBudget } from '../src/signin_budget.ts'
import { HelperError } from '../src/errors.ts'

const refusal = (fn: () => void) => {
  try {
    fn()
  } catch (err) {
    return err as HelperError
  }
  return null
}

test('20 sign-ins per 5 minutes; the 21st waits until the first leaves the window', () => {
  let now = 0
  const b = new SignInBudget(undefined, undefined, () => now, (ms) => ms)
  for (let i = 0; i < 20; i++) {
    b.take()
    now += 10_000
  }
  const err = refusal(() => b.take())
  assert.ok(err)
  assert.equal(err!.code, 'rate_limited')
  assert.equal(err!.failureClass, 'indeterminate')
  assert.equal(err!.details?.retryAfter, 100)
  assert.match(err!.message, /at most 20 key sign-ins per 5 minutes, to stay under the PDS.s limit; retry after 100 s/)
  now = 5 * 60_000
  b.take()
})

test('a 429 stops every sign-in for its Retry-After, or a minute when it says none', () => {
  let now = 0
  const b = new SignInBudget(undefined, undefined, () => now, (ms) => ms)
  b.limited(42)
  assert.equal(refusal(() => b.take())?.details?.retryAfter, 42)
  now = 42_000
  b.take()
  b.limited(null)
  assert.equal(refusal(() => b.take())?.details?.retryAfter, 60)
})

test('no 429 holds sign-ins longer than a day, whatever it says', () => {
  const b = new SignInBudget(undefined, undefined, () => 0, (ms) => ms)
  assert.equal(b.limited(1_764_560_000), 24 * 60 * 60)
  assert.equal(refusal(() => b.take())?.details?.retryAfter, 24 * 60 * 60)
})

test('jitter spreads the waits, never shortening them', () => {
  const b = new SignInBudget(1, 60_000, () => 0)
  b.take()
  const waits = new Set<number>()
  for (let i = 0; i < 20; i++) {
    const s = refusal(() => b.take())!.details!.retryAfter as number
    assert.ok(s >= 60 && s <= 75, String(s))
    waits.add(s)
  }
  assert.ok(waits.size > 1)
})

test("an operator's sign-in (priority) isn't held by this process's own budget, only by the PDS's 429", () => {
  let now = 0
  const b = new SignInBudget(2, 60_000, () => now, (ms) => ms)
  b.take()
  b.take()
  assert.equal(refusal(() => b.take())?.code, 'rate_limited')
  // The budget is spent, but an operator's login goes.
  b.take(true)
  // A 429 from the PDS holds even an operator's.
  b.limited(30)
  const held = refusal(() => b.take(true))
  assert.equal(held?.code, 'rate_limited')
  assert.equal(held?.details?.status, 429)
})

test('at most 250 sign-ins in any 24 hours, an operator\'s included; the wait says how long', () => {
  let now = 0
  const b = new SignInBudget(1_000, 60_000, () => now, (ms) => ms, 250)
  for (let i = 0; i < 250; i++) {
    b.take(i % 2 === 0)
    now += 60_000
  }
  for (const priority of [false, true]) {
    const err = refusal(() => b.take(priority))
    assert.equal(err?.code, 'rate_limited')
    assert.match(err!.message, /at most 250 key sign-ins a day/)
    assert.equal(err?.details?.status, undefined)
    // Until the first of them is a day old.
    assert.equal(err?.details?.retryAfter, (24 * 60 * 60_000 - 250 * 60_000) / 1000)
  }
  now = 24 * 60 * 60_000
  b.take()
})
