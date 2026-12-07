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
  #open = new Map<string, SpaceClient>()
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
      this.#open.delete(`${did} ${uri}`)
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
    const opened = SpaceClient.openSpace(spaceSchema(type), uri as never, {
      agent: client.agent,
      fetch: this.config.fetch,
      didResolver: this.didResolver,
    } as Parameters<typeof SpaceClient.openSpace>[2])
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
    await this.#current(did)
    this.#open.set(`${did} ${space.uri}`, space)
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

  /** Every record of every writer, verified, up to `limit`. */
  async all(did: string, space: SpaceArg, { limit = 200 }: { limit?: number } = {}) {
    return this.#on(did, space, async (s) => {
      const records: unknown[] = []
      let more = false
      for await (const r of s.allRecords()) {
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
      return { records, more }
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
    for (const k of [...this.#open.keys()]) if (k.startsWith(`${did} `)) this.#open.delete(k)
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
 * Whether a refusal is for the session's scope, for sure: the PDS's
 * ScopeMissing or InsufficientScope. Nothing else counts.
 */
export function scopeRefused(err: unknown): boolean {
  const e = err as { error?: string }
  return e?.error === 'ScopeMissing' || e?.error === 'InsufficientScope'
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
