// Space reads and writes for one account, through its OAuth session.
//
// lex-space does the protocol: delegation tokens, space credentials (the pass
// exchange), request signing and MAC checks. This module maps the helper's
// requests onto it and answers JSON at_mcp can read.
import { Client, lexToJson, jsonToLex, type LexValue } from '@atproto/lex'
import {
  lexicons,
  MemberspacePolicyManager,
  SpaceClient,
  SpaceManager,
  SpaceRef,
  listSpaces,
  managedspace,
  memberspace,
  personalspace,
  type SpaceReader,
} from '@atproto/lex-space'
import { createDidResolver, DidCacheMemory } from '@atproto-labs/did-resolver'
import { createHash } from 'node:crypto'
import { classify } from './classify.ts'
import { refused } from './errors.ts'
import { isGone, neverWrote, KeptRepos, KeptSpaceClient } from './kept.ts'
import type { OAuthSessions } from './oauth.ts'
import { FileStore } from './store.ts'
import { spaceSchema } from './types.ts'

export type SpaceArg = string | { type: string; authority?: string; skey?: string }

export type SpacesConfig = {
  stateDir: string
  fetch: typeof globalThis.fetch
  plcDirectoryUrl?: string
  /** Read-only members every new inbox gets (the town AppView). */
  inboxReaders: string[]
}

type SyncCopy = {
  head?: { rev: string; state: string }
  records: Record<string, { cid: string; record: unknown }>
}

const json = (value: unknown) => lexToJson(value as LexValue)

export class Spaces {
  #open = new Map<string, KeptSpaceClient>()
  // What full reads keep between them (kept.ts), each open space its own.
  readonly kept = new KeptRepos()
  // The session key (its DPoP key) each account's open spaces were opened
  // with. A space client is bound to its session's DPoP key; a new sign-in
  // makes a new key, and another process (`at_mcp-accounts login` while the
  // service runs) can make one under this one. A client with the old key
  // is refused (`Invalid DPoP key binding`), and the OAuth client then
  // deletes the new session (TokenInvalidError). So the open spaces of an
  // account whose session changed on disk are dropped before use (#476).
  #keys = new Map<string, string | undefined>()

  async #current(did: string) {
    const key = await this.oauth.sessionKey(did)
    if (this.#keys.has(did) && this.#keys.get(did) !== key) this.forget(did)
    this.#keys.set(did, key)
  }
  readonly didResolver: ReturnType<typeof createDidResolver>
  readonly sync: FileStore<SyncCopy>

  constructor(
    readonly config: SpacesConfig,
    readonly oauth: OAuthSessions,
  ) {
    // A DID document is kept 12 minutes (group-resolution.md §3), and is
    // read again at once when its host says the space has gone (`#on`).
    this.didResolver = createDidResolver({
      fetch: config.fetch,
      plcDirectoryUrl: config.plcDirectoryUrl,
      didCache: new DidCacheMemory({ ttl: DID_TTL_MS, ttlAutopurge: false }),
    } as Parameters<typeof createDidResolver>[0])
    this.sync = new FileStore(`${config.stateDir}/space-sync.json`)
  }

  async client(did: string): Promise<Client> {
    return new Client(await this.oauth.session(did))
  }

  #uri(did: string, space: SpaceArg): { uri: string; type: string } {
    if (typeof space === 'string') {
      const m = /^at:space\/([^/]+)\/([^/]+)\/([^/]+)$/.exec(space)
      if (!m) throw refused('invalid_space', `${space} is not an at:space/ URI`)
      return { uri: space, type: m[2] }
    }
    const authority = space.authority ?? did
    const skey = space.skey ?? 'self'
    return { uri: `at:space/${authority}/${space.type}/${skey}`, type: space.type }
  }

  /**
   * A call on a space with its open client. When the space's host answers
   * in a way that says the space or its group has left it (a group that
   * migrated, Atmosphere Groups §11), or refuses the connection, the space's
   * client and its authority's DID document are dropped and the DID is
   * resolved again; if it now names another host, the call is made once
   * more there, with a new client and new space credentials from that host.
   * Each of these answers means nothing was applied, so a write is safe to
   * send again; any other failure is thrown as it came.
   */
  async #on<T>(did: string, space: SpaceArg, call: (s: SpaceClient) => Promise<T>): Promise<T> {
    try {
      return await call(await this.open(did, space))
    } catch (err) {
      if (!movedAnswer(err)) throw err
      const { uri } = this.#uri(did, space)
      const authority = uri.split('/')[1]
      this.#close(`${did} ${uri}`)
      const before = await this.#hostOf(authority, false)
      const after = await this.#hostOf(authority, true)
      if (!after || after === before) throw err
      return call(await this.open(did, space))
    }
  }

  async #hostOf(did: string, fresh: boolean): Promise<string | undefined> {
    try {
      const doc = await this.didResolver.resolve(did as never, fresh ? ({ noCache: true } as never) : undefined)
      return pdsOf(did, doc as unknown as { service?: unknown })
    } catch {
      return undefined
    }
  }

  /** One SpaceClient per account and space, so its credential is reused. */
  async open(did: string, space: SpaceArg): Promise<SpaceClient> {
    const { uri, type } = this.#uri(did, space)
    const key = `${did} ${uri}`
    await this.#current(did)
    const known = this.#open.get(key)
    if (known) return known
    const client = await this.client(did)
    // Another call may have opened it meanwhile: one client, so one kept copy.
    const meanwhile = this.#open.get(key)
    if (meanwhile) return meanwhile
    const opened = new KeptSpaceClient(this.kept.scope(), client.agent as never, spaceSchema(type) as never, SpaceRef.parse(uri), {
      fetch: this.config.fetch,
      didResolver: this.didResolver,
    } as never)
    this.#open.set(key, opened)
    return opened
  }

  /**
   * Creates a space with `did` as its authority. `personal` uses the
   * personal-space policy (only the account reads it); `member` a member
   * list. An `org.atgrp.inbox` is always a member space open to writes by
   * any group, with the configured readers added read-only.
   */
  async create(
    did: string,
    { type, skey, policy = 'personal', members = [], publicWrite, managingApp }: {
      type: string
      skey?: string
      policy?: 'personal' | 'member' | 'managed'
      members?: { did: string; read?: boolean; write?: boolean }[]
      publicWrite?: boolean
      /** For a managed space (an agent's own): the app that decides access, e.g. `<PDS DID>#town_delve_agent_space`. */
      managingApp?: string
    },
  ) {
    const client = await this.client(did)
    const inbox = type === 'org.atgrp.inbox'
    const built = inbox
      ? memberspace.policy.$build({ publicWrite: true })
      : policy === 'managed'
        ? managedspace.policy.$build({ managingApp: String(managingApp ?? '') })
        : policy === 'member'
          ? memberspace.policy.$build(publicWrite ? { publicWrite: true } : {})
          : personalspace.policy.$build({})
    const space = await SpaceClient.createSpace(
      client.agent,
      spaceSchema(type),
      { policy: built, ...(skey ? { skey } : {}) } as never,
      { fetch: this.config.fetch, didResolver: this.didResolver } as never,
    )
    const readers = inbox ? this.config.inboxReaders.map((d) => ({ did: d, read: true, write: false })) : []
    const all = [...members, ...readers]
    if (all.length) {
      const manager = await SpaceManager.open(client.agent, space.uri, { policies: [MemberspacePolicyManager] })
      await manager.putMembers(all.map((m) => ({ did: m.did, read: m.read ?? true, write: m.write ?? false })) as never)
    }
    return { space: space.uri.toString(), members: all }
  }

  /**
   * The account's inbox, made if it has none, with the configured readers
   * among its members when it is made. A reader the account later removed is
   * not added again: the reader is the account's to remove. Answers which
   * of the configured readers the inbox lists now (`listed`), so AtMcp knows
   * whether the AppView reads it as a member or needs client tokens.
   */
  async ensureInbox(did: string, addReaders = false, vetoed = false) {
    const uri = `at:space/${did}/org.atgrp.inbox/self`
    const client = await this.client(did)
    let created = false
    try {
      await new SpaceManager(client.agent as never, uri as never).getSpace()
    } catch (err) {
      if ((err as { error?: string }).error !== 'SpaceNotFound') throw err
      await SpaceClient.createSpace(
        client.agent,
        spaceSchema('org.atgrp.inbox'),
        { policy: memberspace.policy.$build({ publicWrite: true }) } as never,
        { fetch: this.config.fetch, didResolver: this.didResolver } as never,
      )
      created = true
    }
    const manager = await SpaceManager.open(client.agent, uri as never, { policies: [MemberspacePolicyManager] })
    return { space: uri, created, ...(await listReaders(manager as never, this.config.inboxReaders, created, addReaders, vetoed)) }
  }

  /**
   * A delegation token for `space` from the account's own PDS: single use,
   * good for 60 seconds, to hand to a service that reads the space for the
   * account (the town AppView, through registerSpace).
   */
  async delegationToken(did: string, space: SpaceArg) {
    const client = await this.client(did)
    const uri = typeof space === 'string' ? space : `at:space/${space.authority ?? did}/${space.type}/${space.skey ?? 'self'}`
    const out = (await client.call(lexicons.com.atproto.space.getDelegationToken as never, { space: uri } as never)) as { token: string }
    return { space: uri, token: out.token }
  }

  async list(did: string, { type, authority, cursor, limit }: { type?: string; authority?: string; cursor?: string; limit?: number } = {}) {
    const client = await this.client(did)
    const out = await listSpaces(client, {
      ...(type ? { spaceType: type } : {}),
      ...(authority ? { spaceDid: authority } : {}),
      ...(cursor ? { cursor } : {}),
      ...(limit ? { limit } : {}),
    } as never)
    return json(out)
  }

  async getSpace(did: string, space: SpaceArg) {
    const client = await this.client(did)
    const { uri } = this.#uri(did, space)
    const manager = new SpaceManager(client.agent as never, uri as never)
    return json(await manager.getSpace())
  }

  async createRecord(did: string, space: SpaceArg, collection: string, record: Record<string, unknown>, rkey?: string) {
    return this.#on(did, space, async (s) => {
      const value = jsonToLex({ ...record, $type: collection } as never)
      const res = await s.createRecord(value as never, rkey)
      return json(res.body)
    })
  }

  async putRecord(did: string, space: SpaceArg, collection: string, rkey: string, record: Record<string, unknown>) {
    return this.#on(did, space, async (s) => {
      const value = jsonToLex({ ...record, $type: collection } as never)
      const res = await s.putRecord(value as never, rkey)
      return json(res.body)
    })
  }

  async getRecord(did: string, space: SpaceArg, collection: string, rkey: string, repo?: string) {
    return this.#on(did, space, async (s) => {
      const res = await s.getRecord(collection as never, rkey, repo ? { repo: repo as never } : {})
      return json(res.body)
    })
  }

  async listRecords(
    did: string,
    space: SpaceArg,
    { collection, repo, limit, cursor }: { collection?: string; repo?: string; limit?: number; cursor?: string },
  ) {
    return this.#on(did, space, async (s) => {
      const res = await s.listRecords({
        ...(repo ? { repo } : {}),
        ...(collection ? { collection } : {}),
        ...(limit ? { limit } : {}),
        ...(cursor ? { cursor } : {}),
      } as never)
      return json(res.body)
    })
  }

  /** Deletes every record this account has in `space` (`clearRecords`). */
  async clearRecords(did: string, space: SpaceArg) {
    return this.#on(did, space, async (s) => {
      const res = await s.clearRecords()
      return json(res.body ?? {})
    })
  }

  async deleteRecord(did: string, space: SpaceArg, collection: string, rkey: string) {
    return this.#on(did, space, async (s) => {
      const res = await s.deleteRecord(collection as never, rkey)
      return json(res.body ?? {})
    })
  }

  async writers(did: string, space: SpaceArg, { cursor, limit }: { cursor?: string; limit?: number } = {}) {
    return this.#on(did, space, async (s) => {
      const res = await s.listWriters({ ...(cursor ? { cursor } : {}), ...(limit ? { limit } : {}) } as never)
      return json(res.body)
    })
  }

  /**
   * Every record of every writer, verified, up to `limit`. A repo read
   * before is brought up to date rather than downloaded again (kept.ts). With
   * `untrusted` (a publicWrite space: an invite inbox, an agent inbox),
   * each writer is read on its own (`readWriters`): one whose host refuses
   * or fails is skipped and reported, never failing the read, and a read
   * fetches at most `maxWriters` of them, newest first, within `timeoutMs`.
   * The writers in `first` are read before the others and not counted: ones
   * the account knows, whom strangers must not crowd out.
   *
   * With `members` (a group's space), every writer is read whole, but one
   * that can't be read is reported (`skipped`), never failing the read
   * (`readMembers`).
   */
  async all(
    did: string,
    space: SpaceArg,
    { limit = 200, untrusted = false, members = false, maxWriters, timeoutMs, first }: { limit?: number; untrusted?: boolean; members?: boolean; maxWriters?: number; timeoutMs?: number; first?: string[] } = {},
  ) {
    return this.#on(did, space, async (s) => {
      const records: unknown[] = []
      let more = false
      const read = untrusted
        ? await readWriters(s as unknown as WriterSource, {
            maxWriters,
            timeoutMs,
            limit,
            first,
            owner: this.#uri(did, space).uri.split('/')[1],
            hostOf: (repo) => this.#hostOf(repo, false),
          })
        : undefined
      const group = members && !read ? await readMembers(s as unknown as WriterSource, { timeoutMs, me: did, owner: this.#uri(did, space).uri.split('/')[1], hostOf: (repo) => this.#hostOf(repo, false) }) : undefined
      const source = read ? read.records : group ? group.records : s.allRecords()
      for await (const r of source as AsyncIterable<ReadRecord> | Iterable<ReadRecord>) {
        if (records.length >= limit) {
          more = true
          break
        }
        const rkey = (r as { rkey?: string }).rkey
        const cid = (r as { cid?: { toString(): string } }).cid
        records.push({
          // The record's own URI in the space, as writes answer it.
          uri: rkey ? `${s.uri.toString()}/${r.repo}/${r.collection}/${rkey}` : undefined,
          cid: cid?.toString(),
          repo: r.repo,
          collection: r.collection,
          rkey,
          valid: r.valid,
          record: json(r.record),
          ...(r.valid ? {} : { error: String((r as { error?: unknown }).error) }),
        })
      }
      if (group) return { records, more, skipped: group.skipped }
      if (!read) return { records, more }
      return { records, more: more || read.capped > 0 || read.truncated, writers: read.writers, skipped: read.skipped, unread: read.unread, firstUnread: read.firstUnread, capped: read.capped }
    })
  }

  async members(did: string, space: SpaceArg, op: 'put' | 'remove' | 'list', members: { did: string; read?: boolean; write?: boolean }[] = []) {
    const client = await this.client(did)
    const { uri } = this.#uri(did, space)
    const manager = await SpaceManager.open(client.agent, uri as never, { policies: [MemberspacePolicyManager] })
    if (op === 'put') await manager.putMembers(members.map((m) => ({ did: m.did, read: m.read ?? true, write: m.write ?? false })) as never)
    if (op === 'remove') await manager.removeMembers(members.map((m) => m.did) as never)
    const listed: unknown[] = []
    for await (const m of manager.members()) listed.push(json(m))
    return { members: listed }
  }

  async authorize(did: string, space: SpaceArg) {
    return this.#on(did, space, async (s) => {
      return json(await s.authorize())
    })
  }

  /**
   * Brings the helper's copy of `repo` in `space` up to date and answers what
   * changed. The copy (records and head) lives in the helper's state, so a
   * pull after a restart continues from it.
   */
  async pull(did: string, space: SpaceArg, repo: string) {
    return this.#on(did, space, async (s) => {
      const key = createHash('sha256').update(`${did} ${s.uri} ${repo}`).digest('hex')
      const copy: SyncCopy = (await this.sync.get(key)) ?? { records: {} }
      const head = copy.head
        ? { rev: copy.head.rev, state: new Uint8Array(Buffer.from(copy.head.state, 'base64')) }
        : undefined
      const lookup = (collection: string, rkey: string) => {
        const known = copy.records[`${collection}/${rkey}`]
        return known ? (jsonToLex({ $link: known.cid } as never) as never) : null
      }
      const pulled: SpaceReader.RepoPull = await s.pullRepo({ repo: repo as never, head, lookup } as never)
      const changes: unknown[] = []
      if (pulled.type === 'changes') {
        for (const c of pulled.changes) {
          const k = `${c.collection}/${c.rkey}`
          if (c.cid) copy.records[k] = { cid: c.cid.toString(), record: json(c.record) }
          else delete copy.records[k]
          changes.push({ collection: c.collection, rkey: c.rkey, cid: c.cid?.toString() ?? null, record: c.record ? json(c.record) : null })
        }
      } else if (pulled.type === 'snapshot') {
        copy.records = {}
        for (const r of pulled.records) {
          copy.records[`${r.collection}/${r.rkey}`] = { cid: r.cid.toString(), record: json(r.record) }
          changes.push({ collection: r.collection, rkey: r.rkey, cid: r.cid.toString(), record: json(r.record) })
        }
      } else {
        copy.records = {}
      }
      copy.head = 'head' in pulled && pulled.head
        ? { rev: pulled.head.rev, state: Buffer.from(pulled.head.state).toString('base64') }
        : undefined
      await this.sync.set(key, copy)
      return { type: pulled.type, rev: copy.head?.rev ?? null, changes, held: Object.keys(copy.records).length }
    })
  }

  forget(did: string) {
    for (const k of [...this.#open.keys()]) if (k.startsWith(`${did} `)) this.#close(k)
  }

  #close(key: string) {
    this.#open.get(key)?.close()
    this.#open.delete(key)
  }
}

/** What listReaders needs of a space's manager. */
export interface MembersManager {
  members(): AsyncIterable<{ did: string }>
  putMembers(members: { did: string; read: boolean; write: boolean }[]): Promise<unknown>
}

/**
 * The inbox's readers: added when the inbox is made, or when AtMcp asks
 * again after a sign-in was refused them for its scope (`addReaders`); never
 * to an inbox the account took them off otherwise. Only the missing reader
 * is put, never the other members. A refusal for the session's scope says
 * so (`readersRefused`); any other failure is thrown, for the call to be
 * tried again.
 */
export async function listReaders(manager: MembersManager, readers: string[], created: boolean, addReaders: boolean, vetoed = false) {
  const have = new Set<string>()
  if (!created) for await (const m of manager.members()) have.add(m.did)
  const missing = readers.filter((d) => !have.has(d))
  const listed = readers.filter((d) => have.has(d))
  // The account took the reader off: never listed again, a new inbox's too.
  if (!vetoed && (created || addReaders) && missing.length) {
    try {
      await manager.putMembers(missing.map((d) => ({ did: d, read: true, write: false })))
      return { readers, added: missing, listed: readers }
    } catch (err) {
      if (scopeRefused(err)) return { readers, added: [], listed, readersRefused: (err as { message?: string }).message ?? String(err) }
      throw err
    }
  }
  return { readers, added: [], listed }
}

/**
 * Whether a refusal is for the session's scope, for sure: the live PDS's
 * ScopeMissingError (403, xrpc-server's name for @atproto/oauth-scopes'
 * error), or ScopeMissing or InsufficientScope. Nothing else counts.
 */
export const SCOPE_REFUSALS = new Set(['ScopeMissingError', 'ScopeMissing', 'InsufficientScope'])

export function scopeRefused(err: unknown): boolean {
  const e = err as { error?: string }
  return typeof e?.error === 'string' && SCOPE_REFUSALS.has(e.error)
}

const DID_TTL_MS = 12 * 60 * 1000

// The answers that say a space's host no longer has it, or that nothing
// reached the host: the ones a group that moved gives at its old host.
const MOVED_CODES = new Set([
  'SpaceNotFound',
  'RepoNotFound',
  'GroupNotFound',
  'AccountDeactivated',
  'RepoDeactivated',
  'RepoTakendown',
  'AccountTakendown',
  'RepoSuspended',
  'AccountSuspended',
  'NotFound',
])

export function movedAnswer(err: unknown): boolean {
  const { data } = classify(err) as { data: { class: string; code?: string; status?: number } }
  if (data.class === 'refused' && (MOVED_CODES.has(String(data.code)) || data.status === 404)) return true
  const cause = (err as { cause?: { code?: unknown } })?.cause
  const code = String(cause?.code ?? (err as { code?: unknown })?.code ?? '')
  return code === 'ECONNREFUSED' || code === 'ENOTFOUND'
}

// A DID document's #atproto_pds endpoint, as an origin.
export function pdsOf(did: string, doc: { service?: unknown }): string | undefined {
  for (const s of (Array.isArray(doc?.service) ? doc.service : []) as { id?: string; type?: string; serviceEndpoint?: unknown }[]) {
    if ((s.id === '#atproto_pds' || s.id === `${did}#atproto_pds`) && typeof s.serviceEndpoint === 'string') {
      try {
        return new URL(s.serviceEndpoint).origin
      } catch {
        return undefined
      }
    }
  }
  return undefined
}

type ReadRecord = { repo: string; collection: string; rkey?: string; cid?: unknown; record: unknown; valid: boolean; error?: unknown }

/** What `readWriters` needs of a SpaceReader (lex-space), so tests can stand in for it. */
export type WriterSource = {
  writers(options: { signal?: AbortSignal }): AsyncIterable<{ $type?: string; repo: string; spaceRev?: string }>
  getRepoSnapshot(options: { repo: string; signal?: AbortSignal }): Promise<{ records: { collection: string; rkey: string; cid: unknown; record: unknown }[] }>
  collectionSchema(collection: string): { safeValidate(value: unknown): { success: boolean; value?: unknown; reason?: unknown } }
}

/**
 * How much one read of a publicWrite space may fetch: anyone can become a
 * writer there by writing one record, so a flood of writers, or writers on
 * hosts that stall or refuse, must neither fail the read nor make it slow
 * (#at-mcp-cold-path, muse's inbox, 2026-12-07). The newest writers come
 * first; the rest are counted (`unread`), not fetched.
 */
export const UNTRUSTED_READ = { maxWriters: 50, perWriter: 5, perWriterMs: 8_000, hostLookupMs: 2_000, timeoutMs: 15_000, concurrency: 4 }

// Only valid records are kept, at most `perWriter` of each writer, its newest
// by `createdAt`: a writer is anyone, and the newest writers are read first,
// so one writer serving hundreds of records must not fill the read's `limit`
// and push real groups' invites out (security review of #508). A writer with
// more is counted (`capped`), and the read says so (`more`). Each repo is
// dropped once its records are taken, so at most `concurrency` repos are held
// at once. The space's own authority (`owner`: the account, whose declines
// and codes live in its agent inbox) is read first and whole, outside both
// caps (code review of #508): its records are the ones that must never be
// crowded out.

/**
 * Reads each writer of a space on its own, as lex-space's allRecords does
 * (the writer set, then each repo fetched in full and verified), except that
 * a writer whose DID doesn't resolve (no identity at the PLC directory, no
 * PDS in its document, a document that can't be fetched), or whose host
 * refuses, fails, stalls or answers a repo that doesn't verify, is skipped and reported (`skipped`, with its host and the error),
 * instead of failing the whole read. Records are classified as allRecords
 * classifies them: of a collection the space type declares, and valid
 * against its schema.
 */
export async function readWriters(
  s: WriterSource,
  {
    maxWriters = UNTRUSTED_READ.maxWriters,
    timeoutMs = UNTRUSTED_READ.timeoutMs,
    perWriterMs = UNTRUSTED_READ.perWriterMs,
    perWriter = UNTRUSTED_READ.perWriter,
    hostLookupMs = UNTRUSTED_READ.hostLookupMs,
    concurrency = UNTRUSTED_READ.concurrency,
    limit = Infinity,
    owner = undefined,
    first = [],
    hostOf = async () => undefined,
  }: {
    maxWriters?: number
    timeoutMs?: number
    perWriterMs?: number
    perWriter?: number
    hostLookupMs?: number
    concurrency?: number
    limit?: number
    owner?: string
    first?: string[]
    hostOf?: (repo: string) => Promise<string | undefined>
  } = {},
) {
  const deadline = AbortSignal.timeout(timeoutMs)
  const all = await listed(s, deadline)
  const own = owner !== undefined && all.includes(owner)
  // Listed in ascending spaceRev: the newest writers last, read first; the
  // owner first of all, and not counted against maxWriters.
  // So are the writers the account knows (`first`), next.
  const wanted = new Set(first)
  const known = all.filter((r) => r !== owner && wanted.has(r)).reverse()
  const others = all.filter((r) => r !== owner && !wanted.has(r)).reverse()
  const queue = [...(own ? [owner as string] : []), ...known, ...others.slice(0, maxWriters)]
  const skipped: Skipped[] = []
  const records: ReadRecord[] = []
  let capped = 0
  let firstUnread = 0
  let unread = others.length - Math.min(others.length, maxWriters)
  while (queue.length) {
    if (deadline.aborted) {
      unread += queue.length
      firstUnread = queue.filter((r) => wanted.has(r)).length
      break
    }
    const batch = queue.splice(0, concurrency)
    await Promise.all(
      batch.map(async (repo) => {
        try {
          const snap = await s.getRepoSnapshot({ repo, signal: AbortSignal.any([deadline, AbortSignal.timeout(perWriterMs)]) })
          const valid: ReadRecord[] = []
          for (const r of snap.records) {
            const c = classifyRecord(s, r.collection, r.record)
            if (c.valid) valid.push({ ...r, repo, ...c })
          }
          if (repo === owner) {
            records.unshift(...valid)
          } else {
            valid.sort((a, b) => createdAt(b).localeCompare(createdAt(a)))
            if (valid.length > perWriter) capped++
            records.push(...valid.slice(0, perWriter))
          }
        } catch (err) {
          if (isGone(err)) return
          // The account's own repo is its own PDS's: a failure there fails
          // the read, as listWriters' does, never a silent loss of its
          // declines and codes (code review of #508).
          if (repo === owner) throw err
          skipped.push(await skip(repo, err, { deadline, hostLookupMs, hostOf }))
        }
      }),
    )
  }
  // Newest writers first; within the cap of valid records per writer, the
  // read's limit can be reached only by the owner's records, those of the
  // writers in `first`, and maxWriters × perWriter others. A known writer
  // that loses records to it is counted, as one that wasn't read is.
  firstUnread += new Set(records.slice(limit).map((r) => r.repo).filter((r) => wanted.has(r))).size
  return { records: records.slice(0, limit), writers: all.length, skipped, unread, firstUnread, capped, truncated: records.length > limit }
}

/** The repos in a space's writer set, in the order listed. */
async function listed(s: WriterSource, signal: AbortSignal): Promise<string[]> {
  // A repo listed again was updated while listing: its last entry is current.
  const latest = new Map<string, { $type?: string; repo: string }>()
  for await (const entry of s.writers({ signal })) {
    latest.delete(entry.repo)
    latest.set(entry.repo, entry)
  }
  return [...latest.values()].filter((e) => !String(e.$type ?? '').endsWith('#repoRemoved')).map((e) => e.repo)
}

/** A writer that wasn't read: its host where it's known, and what happened. */
type Skipped = { repo: string; host?: string; error: string }

type HostLookup = { deadline: AbortSignal; hostLookupMs: number; hostOf: (repo: string) => Promise<string | undefined> }

async function skip(repo: string, err: unknown, { deadline, hostLookupMs, hostOf }: HostLookup): Promise<Skipped> {
  // A DID that didn't resolve has no host to look up; any other lookup is
  // held to its own short wait and the read's deadline.
  const didFailed = typeof (err as { code?: unknown }).code === 'string' && String((err as { code: string }).code).startsWith('did-')
  const host = didFailed || deadline.aborted
    ? undefined
    : await Promise.race([
        hostOf(repo).catch(() => undefined),
        new Promise<undefined>((done) => setTimeout(done, hostLookupMs, undefined)),
      ])
  // A writer's DID document and host are anyone's to write: what they say
  // is bounded and kept to one line before it is logged.
  return { repo, host: host === undefined ? undefined : oneLine(host), error: oneLine(describe(err)) }
}

/**
 * How long one read of a group's space may take. at_mcp answers a tool call
 * within 20 s, of which the feed also needs the group's members space (read
 * the same way) and its authors' profiles.
 */
export const MEMBERS_READ = { perWriterMs: 4_000, hostLookupMs: 1_000, timeoutMs: 7_000, concurrency: 8, stalledMs: 5 * 60_000 }

/**
 * Reads a group's space: every record of every writer, in the writers' order
 * and classified, as lex-space's allRecords gives them, except that a member
 * whose repo can't be read is skipped and reported (#550). A member's server
 * is their choice, so one that is down, refused by the guard, or hostile must
 * not take the group from everyone else.
 *
 * Some failures still fail the read:
 * - The group's own repo (`owner`) holds its moderators' takedowns: without
 *   it, posts they removed would be shown. It is asked for even when the
 *   space doesn't list it, and may be absent only then (a group that never
 *   wrote here).
 * - The reading account's own server (`me`) refusing its session: at_mcp
 *   renews the session on that error, which naming the account as unread
 *   would hide.
 * - No server at all answered: the fault is on this side, and an empty group
 *   would be a false answer.
 *
 * Servers that stall can use up the read's time, so the members who wrote
 * last are read first, and one that stalled lately after all the others.
 */
const stalled = new Map<string, number>()

function noteStall(repo: string, until: number) {
  stalled.delete(repo)
  stalled.set(repo, until)
  if (stalled.size > 1_000) stalled.delete(stalled.keys().next().value as string)
}

export async function readMembers(
  s: WriterSource,
  {
    owner,
    me,
    timeoutMs = MEMBERS_READ.timeoutMs,
    perWriterMs = MEMBERS_READ.perWriterMs,
    hostLookupMs = MEMBERS_READ.hostLookupMs,
    concurrency = MEMBERS_READ.concurrency,
    hostOf = async () => undefined,
  }: { owner?: string; me?: string; timeoutMs?: number; perWriterMs?: number; hostLookupMs?: number; concurrency?: number; hostOf?: (repo: string) => Promise<string | undefined> } = {},
) {
  const deadline = AbortSignal.timeout(timeoutMs)
  const all = await listed(s, deadline)
  const read = new Map<string, ReadRecord[]>()
  const skipped = new Map<string, Skipped>()
  let firstError: unknown
  let answered = 0
  const unlisted = owner !== undefined && !all.includes(owner)
  if (unlisted) all.unshift(owner)
  const now = Date.now()
  const slow = (repo: string) => (stalled.get(repo) ?? 0) > now
  const others = all.filter((r) => r !== owner).reverse()
  const queue = [...others.filter((r) => !slow(r)), ...others.filter(slow)]
  // The group's own beside the others, never waiting for one of them.
  if (owner !== undefined) queue.unshift(owner)
  const worker = async () => {
    for (let repo = queue.shift(); repo !== undefined; repo = queue.shift()) {
      const own = AbortSignal.timeout(perWriterMs)
      try {
        // Out of time: the rest are named, not asked.
        deadline.throwIfAborted()
        const snap = await s.getRepoSnapshot({ repo, signal: AbortSignal.any([deadline, own]) })
        stalled.delete(repo)
        const from = repo
        read.set(repo, snap.records.map((r) => ({ ...r, repo: from, ...classifyRecord(s, r.collection, r.record) })))
        answered++
      } catch (err) {
        // The host answered: this member has nothing here.
        if (isGone(err) && (repo !== owner || (unlisted && neverWrote(err)))) {
          answered++
          continue
        }
        if (repo === owner || (repo === me && classify(err).data.class === 'auth_refused')) {
          queue.length = 0
          throw err
        }
        if (own.aborted) noteStall(repo, Date.now() + MEMBERS_READ.stalledMs)
        firstError ??= err
        skipped.set(repo, await skip(repo, err, { deadline, hostLookupMs, hostOf }))
      }
    }
  }
  await Promise.all(Array.from({ length: Math.min(concurrency, queue.length) }, worker))
  if (skipped.size && !answered) throw firstError
  return { records: all.flatMap((r) => read.get(r) ?? []), skipped: all.flatMap((r) => skipped.get(r) ?? []) }
}

const createdAt = (r: ReadRecord) => {
  const v = (r.record as { createdAt?: unknown } | null)?.createdAt
  return typeof v === 'string' ? v : ''
}

function classifyRecord(s: WriterSource, collection: string, value: unknown): { valid: boolean; record: unknown; error?: unknown } {
  const $type = value && typeof value === 'object' ? (value as { $type?: unknown }).$type : undefined
  if ($type !== collection) return { valid: false, record: value, error: `$type ${String($type)} isn't its collection ${collection}` }
  let schema
  try {
    schema = s.collectionSchema(collection)
  } catch {
    return { valid: false, record: value, error: `${collection} isn't a collection of this space type` }
  }
  const r = schema.safeValidate(value)
  return r.success ? { valid: true, record: r.value } : { valid: false, record: value, error: r.reason }
}

// Control characters (C0, DEL, C1), line and paragraph separators, and
// bidirectional overrides and isolates: what could split a log line or make
// it read other than it is.
function oneLine(text: string): string {
  return text.replace(/[\u0000-\u001f\u007f-\u009f\u2028\u2029\u200e\u200f\u202a-\u202e\u2066-\u2069]+/g, ' ').slice(0, 200)
}

// What a writer's host said, short: its XRPC error and status, or the kind of failure.
function describe(err: unknown): string {
  if ((classify(err).data as { code?: string }).code === 'host_refused') return "host_refused: its address isn't a public one"
  const e = err as { error?: unknown; status?: unknown; name?: unknown; message?: unknown }
  if (typeof e?.error === 'string') return typeof e.status === 'number' ? `${e.status} ${e.error}` : e.error
  // The writer's DID didn't resolve (@atproto/did's DidError: a PLC 404, a
  // document that couldn't be fetched or read), before any host was asked.
  const code = (err as { code?: unknown })?.code
  if (typeof code === 'string' && code.startsWith('did-')) {
    const m = typeof e.message === 'string' ? e.message : ''
    return `its DID didn't resolve (${code}${typeof e.status === 'number' ? ` ${e.status}` : ''}: ${m})`.slice(0, 200)
  }
  if (e?.name === 'TimeoutError' || e?.name === 'AbortError') return 'no answer in time'
  const m = typeof e?.message === 'string' ? e.message : String(err)
  return `${typeof e?.name === 'string' ? e.name + ': ' : ''}${m}`.slice(0, 200)
}
