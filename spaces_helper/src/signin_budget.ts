// How many signed authorizes this process sends, so it stays under the
// PDS's limit on them. The reference limit (the `agent-authorization`
// rate-limit policy) is 30 per 5 minutes and 300 a day per client address,
// counted alike for known and unknown keys. This process takes at most
// `max` per `windowMs` (20 per 5 minutes by default), leaving room for the
// address's other sign-ins: another at_mcp process, a pairing, a person.
//
// A sign-in past the budget isn't sent: it fails at once as `rate_limited`,
// `indeterminate`, with the seconds until a slot frees (plus a little
// jitter, so many accounts waiting don't all come back at once). A 429 from
// the PDS stops every sign-in here until its Retry-After has passed.
import { indeterminate } from './errors.ts'

export const DEFAULT_MAX = 20
export const DEFAULT_WINDOW_MS = 5 * 60_000
// The PDS also allows 300 signed authorizes a day from one address, and
// past them refuses for up to a day: this process sends at most 250 in any
// 24 hours, operators' sign-ins included, so it never reaches that.
export const DEFAULT_DAY_MAX = 250
export const DAY_MS = 24 * 60 * 60_000
// A 429 that doesn't say how long: a minute.
const DEFAULT_RETRY_MS = 60_000
// The longest a 429 holds sign-ins here, whatever it says: the PDS's daily
// limit is the longest it has, and a wrong value must not hold them longer.
export const MAX_RETRY_MS = 24 * 60 * 60_000

export class SignInBudget {
  #sent: number[] = []
  #day: number[] = []
  #blockedUntil = 0

  constructor(
    readonly max = DEFAULT_MAX,
    readonly windowMs = DEFAULT_WINDOW_MS,
    readonly now: () => number = Date.now,
    readonly jitter: (ms: number) => number = (ms) => Math.round(ms * (1 + Math.random() * 0.25)),
    readonly dayMax = DEFAULT_DAY_MAX,
  ) {}

  /**
   * Takes a slot for one signed authorize, or fails `rate_limited`. A
   * `priority` sign-in (one an operator asked for: starting, reconnecting
   * or reloading an account) isn't held by this process's own budget, only
   * by a 429 the PDS answered: it still counts in the window.
   */
  take(priority = false): void {
    this.check(priority)
    this.#sent.push(this.now())
    this.#day.push(this.now())
  }

  /**
   * Fails `rate_limited` when a signed authorize couldn't go now, taking
   * nothing: a sign-in checks this before it sends anything at all (its
   * pushed authorization request, its preview), so a sign-in held here
   * sends no request.
   */
  check(priority = false): void {
    const now = this.now()
    this.#sent = this.#sent.filter((t) => now - t < this.windowMs)
    this.#day = this.#day.filter((t) => now - t < DAY_MS)
    let waitMs = 0
    let why = ''
    let pds = false
    if (now < this.#blockedUntil) {
      waitMs = this.#blockedUntil - now
      why = 'the PDS limited sign-ins from this address'
      pds = true
    } else if (this.#day.length >= this.dayMax) {
      // Every sign-in, an operator's too: the PDS's daily limit, once
      // reached, refuses this address for up to a day.
      waitMs = this.#day[0] + DAY_MS - now
      why = `at_mcp sends at most ${this.dayMax} key sign-ins a day, to stay under the PDS's daily limit`
    } else if (!priority && this.#sent.length >= this.max) {
      waitMs = this.#sent[0] + this.windowMs - now
      why = `at_mcp sends at most ${this.max} key sign-ins per ${Math.round(this.windowMs / 60_000)} minutes, to stay under the PDS's limit`
    }
    if (waitMs > 0) {
      const retryAfter = Math.max(1, Math.ceil(this.jitter(waitMs) / 1000))
      // Held for the PDS's own 429 still carries its status: it is the
      // PDS's limit being waited out, not at_mcp's budget.
      throw indeterminate('rate_limited', `Sign-in not sent: ${why}; retry after ${retryAfter} s`, {
        retryAfter,
        local: true,
        ...(pds ? { status: 429 } : {}),
      })
    }
  }

  /**
   * A 429 from the PDS: no sign-in until `retryAfter` seconds have passed
   * (a minute when it gave none). Answers the seconds now waited.
   */
  limited(retryAfter: number | null): number {
    const ms = retryAfter && retryAfter > 0 ? Math.min(retryAfter * 1000, MAX_RETRY_MS) : DEFAULT_RETRY_MS
    this.#blockedUntil = Math.max(this.#blockedUntil, this.now() + ms)
    return Math.ceil((this.#blockedUntil - this.now()) / 1000)
  }
}
