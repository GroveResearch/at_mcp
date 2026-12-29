// Repos kept in memory between reads of a space, so that a read asks each
// writer's host what changed instead of downloading the whole repo again.
//
// A kept repo is never an answer by itself. Every read lists the space's
// writers (the space's host decides again whether the account may read), and
// every kept repo is brought up to date with its writer's own host
// (`listRepoOps`, lex-space's `syncRepo`) before any record of it is used.
// The writer list alone would not do: its `spaceRev` moves only once the
// writer's PDS has told the space's host of a write, which can fail or be
// refused, and an account deactivated, taken down or deleted doesn't move it.
//
// Memory only: these are private posts, and nothing here is written to disk.
import { cidForLex, decode, encode, type Cid, type LexMap } from '@atproto/lex'
import { XrpcResponseError } from '@atproto/lex-client'
import { RepoGapError, SpaceClient, type SpaceReader } from '@atproto/lex-space'
import { classify } from './classify.ts'

export const KEPT = {
  /** All kept repos of all accounts together, as counted by `sizeOf`. */
  maxBytes: 32 * 1024 * 1024,
  /** A larger repo isn't kept: it is downloaded each time, as before. */
  maxRepoBytes: 4 * 1024 * 1024,
  /** How long a host may take to say what changed before the repo is downloaded instead. */
  syncMs: 1_500,
  /** How long a repo isn't kept once its host couldn't say what changed but served the repo. */
  pauseMs: 15 * 60_000,
}

// What a record (its key, CID and map entry) and a repo (its LtHash state,
// 2 KB, and head) take beside the records' bytes, roughly.
const RECORD_OVERHEAD = 512
const REPO_OVERHEAD = 4096

// The answers that say a writer's repo holds nothing readable, as
// lex-space's allRecords takes them.
const GONE = ['RepoNotFound', 'RepoTakendown', 'RepoSuspended', 'RepoDeactivated']

/** No repo there at all: its account never wrote in this space. */
export const neverWrote = (err: unknown) => err instanceof XrpcResponseError && String(err.error) === 'RepoNotFound'

export const isGone = (err: unknown) => err instanceof XrpcResponseError && GONE.includes(String(err.error))

// Records are kept as their CBOR, the bytes their CID was checked against,
// and decoded for each read: a read can't change what the next one gets, and
// their size is known.
type KeptRecord = { collection: string; rkey: string; cid: Cid; bytes: Uint8Array }
export type KeptRepo = { head: SpaceReader.RepoHead; records: ReadonlyMap<string, KeptRecord> }

const sizeOf = (repo: KeptRepo) => {
  let size = REPO_OVERHEAD
  for (const r of repo.records.values()) size += r.bytes.length + RECORD_OVERHEAD
  return size
}

type Slot = { scope: KeptScope; repo: string; value: KeptRepo; size: number }

/** The process's kept repos: one memory bound for all, the least recently read dropped first. */
export class KeptRepos {
  #slots = new Set<Slot>()
  bytes = 0

  constructor(readonly limits: typeof KEPT = KEPT) {}

  get size() {
    return this.#slots.size
  }

  scope() {
    return new KeptScope(this)
  }

  add(slot: Slot) {
    this.#slots.add(slot)
    this.bytes += slot.size
    for (const oldest of this.#slots) {
      if (this.bytes <= this.limits.maxBytes) break
      oldest.scope.drop(oldest.repo)
    }
  }

  touch(slot: Slot) {
    this.#slots.delete(slot)
    this.#slots.add(slot)
  }

  remove(slot: Slot) {
    if (this.#slots.delete(slot)) this.bytes -= slot.size
  }
}

/** What is kept for one account in one space, by writer. Nothing in it is reachable from another account's reads. */
export class KeptScope {
  #slots = new Map<string, Slot>()
  #paused = new Map<string, number>()
  #closed = false

  constructor(readonly all: KeptRepos) {}

  get(repo: string): KeptRepo | undefined {
    const slot = this.#slots.get(repo)
    if (slot) this.all.touch(slot)
    return slot?.value
  }

  put(repo: string, value: KeptRepo) {
    this.drop(repo)
    const size = sizeOf(value)
    // A read still running when its space was closed keeps nothing.
    if (this.#closed || this.paused(repo) || size > this.all.limits.maxRepoBytes) return
    const slot = { scope: this, repo, value, size }
    this.#slots.set(repo, slot)
    this.all.add(slot)
  }

  drop(repo: string) {
    const slot = this.#slots.get(repo)
    if (!slot) return
    this.#slots.delete(repo)
    this.all.remove(slot)
  }

  /** Not kept for a while: its host serves the repo but can't say what changed in it. */
  pause(repo: string) {
    this.#paused.set(repo, Date.now() + this.all.limits.pauseMs)
  }

  paused(repo: string) {
    const until = this.#paused.get(repo)
    if (until === undefined) return false
    if (Date.now() < until) return true
    this.#paused.delete(repo)
    return false
  }

  /** Drops every repo that isn't among the space's `writers`. */
  retain(writers: ReadonlySet<string>) {
    for (const repo of [...this.#slots.keys()]) if (!writers.has(repo)) this.drop(repo)
    for (const repo of [...this.#paused.keys()]) if (!writers.has(repo)) this.#paused.delete(repo)
  }

  clear() {
    for (const repo of [...this.#slots.keys()]) this.drop(repo)
  }

  close() {
    this.#closed = true
    this.clear()
  }
}

/**
 * A space client whose full reads (`allRecords`, and `readWriters` in
 * spaces.ts) download a repo once, then bring it up to date. Only where a
 * repo's records come from changes: the writer set, order, checks,
 * classification and errors stay lex-space's and `readWriters`' own.
 */
export class KeptSpaceClient extends SpaceClient {
  #kept: KeptScope

  constructor(kept: KeptScope, ...args: ConstructorParameters<typeof SpaceClient>) {
    super(...args)
    this.#kept = kept
  }

  /** The space is no longer read through this client: what it kept goes now. */
  close() {
    this.#kept.close()
  }

  override async *writers(options: Parameters<SpaceClient['writers']>[0] = {}): ReturnType<SpaceClient['writers']> {
    const listed = new Set<string>()
    try {
      for await (const entry of super.writers(options)) {
        // The last entry for a repo is the current one.
        if (entry.$type === 'com.atproto.space.defs#repoRemoved') listed.delete(entry.repo)
        else listed.add(entry.repo)
        yield entry
      }
    } catch (err) {
      // Refused, not merely unanswered: the account may read nothing here.
      if (classify(err).data.class !== 'indeterminate') this.#kept.clear()
      throw err
    }
    if (!options.cursor) this.#kept.retain(listed)
  }

  override async getRepoSnapshot({ repo, signal }: Parameters<SpaceClient['getRepoSnapshot']>[0]) {
    const known = this.#kept.get(repo)
    let unsynced = false
    if (known) {
      try {
        return await this.#update(repo, known, signal)
      } catch (err) {
        this.#kept.drop(repo)
        // What the download would answer too.
        if (isGone(err) || signal?.aborted) throw err
        // A gap is an ordinary answer (the host's log was cleared, say): the
        // repo is downloaded, and kept again. Anything else, such as a host
        // without listRepoOps, would cost a failed request at every read.
        unsynced = !(err instanceof RepoGapError)
      }
    }
    // Before the download, which may not finish in what the read has left:
    // the next read then starts with the download instead of waiting again.
    if (unsynced) this.#kept.pause(repo)
    const snapshot = await super.getRepoSnapshot({ repo, signal })
    if (!this.#kept.paused(repo)) {
      const kept = await keep(snapshot).catch(() => undefined)
      if (kept) this.#kept.put(repo, kept)
    }
    return snapshot
  }

  // The kept repo with what its host says changed since, checked by syncRepo
  // against the repo's authenticated commit, as a download is.
  async #update(repo: Parameters<SpaceClient['getRepoSnapshot']>[0]['repo'], known: KeptRepo, signal?: AbortSignal) {
    const limit = AbortSignal.timeout(this.#kept.all.limits.syncMs)
    const { commit, head, changes } = await this.syncRepo({
      repo,
      head: known.head,
      lookup: (collection: string, rkey: string) => known.records.get(`${collection}/${rkey}`)?.cid ?? null,
      signal: signal ? AbortSignal.any([signal, limit]) : limit,
    })
    let records = known.records
    if (changes.length) {
      const next = new Map(records)
      for (const c of changes) {
        const path = `${c.collection}/${c.rkey}`
        if (c.cid) next.set(path, await keepRecord({ ...c, cid: c.cid, record: c.record as LexMap }))
        else next.delete(path)
      }
      // In path order, as a download lists them.
      records = new Map([...next].sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0)))
    }
    this.#kept.put(repo, { head, records })
    return {
      commit,
      head,
      records: [...records.values()].map(({ collection, rkey, cid, bytes }) => ({ collection, rkey, cid, record: decode(bytes) as LexMap })),
    } as SpaceReader.RepoSnapshot
  }
}

async function keep(snapshot: SpaceReader.RepoSnapshot): Promise<KeptRepo> {
  const records = new Map<string, KeptRecord>()
  for (const r of snapshot.records) records.set(`${r.collection}/${r.rkey}`, await keepRecord(r))
  return { head: snapshot.head, records }
}

// The record's bytes, held to its CID here too, so a record can only be kept
// as exactly what the commit covers.
async function keepRecord({ collection, rkey, cid, record }: { collection: string; rkey: string; cid: Cid; record: LexMap }): Promise<KeptRecord> {
  if (!(await cidForLex(record)).equals(cid)) throw new Error(`record ${collection}/${rkey} does not match its cid`)
  return { collection, rkey, cid, bytes: encode(record) }
}
