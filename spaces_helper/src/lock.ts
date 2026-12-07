// A lock several processes on one state folder share: an exclusive lock
// file holding its owner's pid, a token of its own, and its time. It is
// written whole under another name first and then linked into place, which
// fails if the lock exists, so a lock file is never seen empty or half
// written, even when its owner is killed while taking it. at_mcp runs one
// helper per installation, but several at_mcp processes (a service and a
// stdio client, say) may share a state folder, and an OAuth refresh token is
// good for one refresh: two refreshing at once would lose the session.
//
// Its owner keeps it fresh while it holds it: it touches the file every
// HEARTBEAT_MS. A lock is taken over when its owner has died; when its owner
// is alive, only once the file is older than STALE_MS and this waiter has
// itself watched it go untouched for QUIET_MS of its own running time (a
// pid reused after its owner died). Wall-clock age alone never takes a live
// owner's lock: on a machine that was paused, the wall clock jumps by the
// whole pause on resume and every held lock looks old, while its owner (a
// refresh still waiting for its answer) touches it again within
// HEARTBEAT_MS. Waiting is timed on the monotonic clock for the same reason.
// STALE_MS is long (10 minutes) because a live owner that has stopped
// touching its lock is far more often paused (SIGSTOP, a suspended
// container, a debugger) than a reused pid: a paused owner resumes and
// finishes its refresh, and a waiter that took its lock over meanwhile
// would present the same refresh token again, which the PDS answers as a
// replay by ending the session (story 479 case 4, run 47764026631: every
// at_mcp process paused 70 s). A reused pid only delays a takeover by that
// long; a dead owner's lock is taken over at once.
// A lock that can't be read (left by an older helper that wrote its lock in
// place) is taken over once UNREADABLE_MS have passed.
import { randomBytes } from 'node:crypto'
import { link, mkdir, readdir, readFile, rename, stat, unlink, utimes, writeFile } from 'node:fs/promises'
import { join } from 'node:path'

const STALE_MS = 10 * 60_000
const HEARTBEAT_MS = 5_000
const QUIET_MS = 3 * HEARTBEAT_MS
const WAIT_MS = 30_000
const UNREADABLE_MS = 2_000

function alive(pid: number) {
  try {
    process.kill(pid, 0)
    return true
  } catch (err) {
    return (err as NodeJS.ErrnoException).code === 'EPERM'
  }
}

/**
 * The lock file's name for a lock name (`oauth:<request>`, `store:<file>`):
 * the name with every character but letters, digits, `.`, `_` and `-`
 * written as `_`, cut to 120 characters. Lock names are AtMcp's own and
 * distinct within that length.
 */
export function lockFileName(name: string): string {
  return name.replace(/[^A-Za-z0-9._-]/g, '_').slice(0, 120) + '.lock'
}

/** The lock's timings, in ms: the defaults above, shorter in tests. */
export type LockTimings = { staleMs?: number; heartbeatMs?: number; quietMs?: number; waitMs?: number }

export async function withFileLock<T>(dir: string, name: string, fn: () => Promise<T>, timings: LockTimings = {}): Promise<T> {
  const { staleMs = STALE_MS, heartbeatMs = HEARTBEAT_MS, quietMs = QUIET_MS, waitMs = WAIT_MS } = timings
  await mkdir(dir, { recursive: true, mode: 0o700 })
  const path = join(dir, lockFileName(name))
  const deadline = performance.now() + waitMs
  // The live owner's lock this waiter is watching: its token, its mtime,
  // and when (monotonic) this waiter first saw that mtime.
  let watched: { token: string; mtime: number; since: number } | undefined
  await removeDeadDrafts(dir)
  let token: string
  for (;;) {
    const taken = await take(path)
    if (taken) {
      token = taken
      break
    }
    let stale = false
    // The lock judged stale, by its content: a takeover removes only that.
    let judged: string | null = null
    try {
      const raw = await readFile(path, 'utf8')
      judged = raw
      const held = JSON.parse(raw) as { pid: number; at: number; token?: string }
      if (!alive(held.pid)) {
        stale = true
      } else {
        const mtime = (await stat(path)).mtimeMs
        const key = String(held.token ?? held.at)
        if (!watched || watched.token !== key || watched.mtime !== mtime) {
          watched = { token: key, mtime, since: performance.now() }
        }
        stale = Date.now() - mtime > staleMs && performance.now() - watched.since > quietMs
      }
    } catch {
      // Just removed, or unreadable: an unreadable lock that has stayed so
      // is not being written by anyone.
      stale = await stat(path).then(
        (st) => Date.now() - st.mtimeMs > UNREADABLE_MS,
        () => false,
      )
    }
    if (stale) {
      await takeOver(path, judged)
      watched = undefined
      continue
    }
    if (performance.now() > deadline) throw new LockTimeout(name)
    await new Promise((r) => setTimeout(r, 25 + Math.random() * 50))
  }
  const beat = setInterval(() => {
    const now = new Date()
    void utimes(path, now, now).catch(() => {})
  }, heartbeatMs)
  beat.unref()
  try {
    return await fn()
  } finally {
    clearInterval(beat)
    // Removed only while it is still this holder's: a lock taken over from
    // under it (its owner was judged gone) is the new owner's to remove.
    const still = await readFile(path, 'utf8').then(
      (s) => (JSON.parse(s) as { token?: string }).token === token,
      () => false,
    )
    if (still) await unlink(path).catch(() => {})
  }
}

/** Waiting for a lock gave up: nothing was done under it. */
export class LockTimeout extends Error {
  constructor(readonly lock: string) {
    super(`timed out waiting for the lock ${lock}`)
    this.name = 'LockTimeout'
  }
}

// Removes the stale lock at `path`, and only it: moved aside under a name of
// this waiter's own (one waiter's rename wins), then checked. If what was
// moved isn't the lock judged stale (another waiter took over first and a
// new holder linked its own), it is put back. `judged` null: an unreadable
// lock, removed as it is.
export async function takeOver(path: string, judged: string | null) {
  const aside = `${path}.${process.pid}.${randomBytes(4).toString('hex')}.stale`
  try {
    await rename(path, aside)
  } catch {
    return
  }
  const moved = await readFile(aside, 'utf8').catch(() => null)
  if (judged != null && moved !== judged) await link(aside, path).catch(() => {})
  await unlink(aside).catch(() => {})
}

// Writes the lock whole under a draft name, then links it into place: this
// holder's token when this process now holds it, null when another does.
async function take(path: string): Promise<string | null> {
  const token = randomBytes(8).toString('hex')
  const draft = `${path}.${process.pid}.${randomBytes(4).toString('hex')}.draft`
  await writeFile(draft, JSON.stringify({ pid: process.pid, token, at: Date.now() }), { mode: 0o600, flag: 'wx' })
  try {
    await link(draft, path)
    return token
  } catch (err) {
    if ((err as NodeJS.ErrnoException).code !== 'EEXIST') throw err
    return null
  } finally {
    await unlink(draft).catch(() => {})
  }
}

// A draft is left only by a process killed while taking a lock.
async function removeDeadDrafts(dir: string) {
  for (const file of await readdir(dir).catch(() => [] as string[])) {
    const pid = /\.(\d+)\.[0-9a-f]{8}\.(draft|stale)$/.exec(file)?.[1]
    if (pid && !alive(Number(pid))) await unlink(join(dir, file)).catch(() => {})
  }
}
