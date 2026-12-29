// A space and its writers' hosts, in process: what a full read of a space
// asks of them (credentials, listWriters, getRepo, listRepoOps), answered with
// @atproto/space's own commits, archives and MACs, so lex-space verifies it
// as it verifies a real host's. Requests are recorded, and hosts can be made
// to refuse, fail or stall.
import { P256Keypair } from '@atproto/crypto'
import { cidForLex, encode, lexToJson, type Cid, type LexMap } from '@atproto/lex'
import {
  COMMIT_MAC_PROFILE, RepoCommit, createCommitMacHeaders, createSpaceCredential, decapsulate, parseMacRequest, writeRepoStar,
} from '@atproto/space'
import { TID } from '@atproto/common-web'
import { Spaces } from '../src/spaces.ts'

export const GROUP = 'did:plc:groupaaaaaaaaaaaaaaaaaaa'
export const SPACE = `at:space/${GROUP}/town.delve.space.feed/general`
export const POST = 'town.delve.feed.post'

type Rec = { cid: Cid; value: LexMap }
type Op = { rev: string; collection: string; rkey: string; cid: string | null; prev: string | null }
type Repo = { rev: string; records: Map<string, Rec>; ops: Op[]; did: string }
type Fault = (method: string, req: Request) => Response | Promise<Response> | undefined

const answer = (status: number, body: unknown, headers: Record<string, string> = {}) =>
  new Response(JSON.stringify(body), { status, headers: { 'content-type': 'application/json', ...headers } })
export const refuse = (error: string, status = 400) => () => answer(status, { error, message: error })

// A request waiting on a fault is held, with the one it was made from, as the
// helper's own fetch holds it (`hold`). Held here, outside the mock: a mock
// that only waits is itself collected.
const waiting = new Set<unknown[]>()

export async function mockSpace() {
  const signing = await P256Keypair.create()
  const kems = new Map<string, P256Keypair>()
  const repos = new Map<string, Repo>()
  const members = new Set<string>()
  const credentials = new Map<string, string>()
  // The writer set as the space's host knows it, oldest change first.
  const writers = new Map<string, { removed?: boolean; spaceRev: string; repoRev: string; data: Uint8Array }>()
  let last: string | undefined
  const next = () => (last = TID.nextStr(last))
  const calls: { method: string; repo?: string }[] = []
  const faults = new Map<string, Fault>()

  const commitOf = (r: Repo) =>
    RepoCommit.fromRecords([...r.records].map(([path, { cid }]) => ({ collection: path.split('/')[0], rkey: path.split('/')[1], cid })) as never)
      .toCommit({ space: SPACE, repo: r.did, rev: r.rev } as never)

  const list = (did: string) => {
    const r = repos.get(did)!
    writers.delete(did)
    writers.set(did, { spaceRev: next(), repoRev: r.rev, data: commitOf(r).data })
  }

  const host = {
    calls,
    count: (method: string, repo?: string) => calls.filter((c) => c.method === method && (!repo || c.repo === repo)).length,
    reset: () => void calls.splice(0),
    allow: (...dids: string[]) => dids.forEach((d) => members.add(d)),
    /** Takes an account's access away, its credentials with it. */
    revoke(did: string) {
      members.delete(did)
      for (const [token, holder] of credentials) if (holder === did) credentials.delete(token)
    },
    /** What `did`'s own host answers instead (or GROUP's, for the space's host); undefined to answer normally. */
    fault: (did: string, fault?: Fault) => void (fault ? faults.set(did, fault) : faults.delete(did)),
    removeWriter: (did: string) => void (writers.delete(did), writers.set(did, { removed: true, spaceRev: next(), repoRev: '', data: new Uint8Array() })),
    /** Writes (or, with null, deletes) a record; `told: false` leaves the space's host unaware. */
    async write(did: string, rkey: string, value: LexMap | null, { told = true, collection = POST } = {}) {
      if (!kems.has(did)) kems.set(did, await P256Keypair.create())
      let r = repos.get(did)
      if (!r) repos.set(did, (r = { did, rev: '', records: new Map(), ops: [] }))
      const path = `${collection}/${rkey}`
      const prev = r.records.get(path)?.cid.toString() ?? null
      const cid = value && (await cidForLex(value))
      r.rev = next()
      if (value && cid) r.records.set(path, { cid, value })
      else r.records.delete(path)
      r.ops.push({ rev: r.rev, collection, rkey, cid: cid?.toString() ?? null, prev })
      if (told) list(did)
    },
    /** Deletes every record without logging it, as clearRecords does. */
    clear(did: string) {
      const r = repos.get(did)!
      Object.assign(r, { records: new Map(), ops: [], rev: next() })
      list(did)
    },
  }

  const fetch = (async (input: RequestInfo | URL, init?: RequestInit) => serve(new Request(input as RequestInfo, init), false, input)) as typeof globalThis.fetch
  const serve = async (req: Request, faultless = false, from: unknown = req): Promise<Response> => {
    const url = new URL(req.url)
    req.signal.throwIfAborted()
    if (url.host === 'plc.test') {
      const did = decodeURIComponent(url.pathname.slice(1))
      if (!kems.has(did)) kems.set(did, await P256Keypair.create())
      return answer(200, {
        '@context': ['https://www.w3.org/ns/did/v1'],
        id: did,
        verificationMethod: [{ id: `${did}#atproto_kem`, type: 'Multikey', controller: did, publicKeyMultibase: kems.get(did)!.did().slice('did:key:'.length) }],
        service: [{ id: '#atproto_pds', type: 'AtprotoPersonalDataServer', serviceEndpoint: 'https://pds.test' }],
      })
    }
    const method = url.pathname.replace('/xrpc/com.atproto.space.', '')
    const repo = url.searchParams.get('repo') ?? undefined
    if (!faultless) {
      calls.push({ method, repo })
      const held = [req, from]
      waiting.add(held)
      const faulty = await Promise.resolve(faults.get(repo ?? GROUP)?.(method, req)).finally(() => waiting.delete(held))
      if (faulty) return faulty
    }

    const session = req.headers.get('x-session')
    if (method === 'getDelegationToken') return answer(200, { token: `delegation:${session}` })
    if (method === 'authorizeSpaceSync') {
      const body = (await req.json()) as { delegationToken: string; credentialKey: string }
      const did = body.delegationToken.slice('delegation:'.length)
      if (!members.has(did)) return answer(400, { error: 'SpaceNotFound', message: 'space not found' })
      const credential = await createSpaceCredential({ iss: GROUP, sub: SPACE, keyId: body.credentialKey, keypair: signing } as never)
      credentials.set(credential, did)
      return answer(200, { credential })
    }
    const token = (req.headers.get('authorization') ?? '').replace('Atproto-Space-Credential ', '')
    if (!credentials.has(token) && !(session && session === repo)) return answer(401, { error: 'CredentialRevoked', message: 'revoked' })

    if (method === 'listWriters') {
      const cursor = url.searchParams.get('cursor')
      const all = [...writers].filter(([, w]) => !cursor || w.spaceRev > cursor).slice(0, 100)
      return answer(200, {
        cursor: all.at(-1)?.[1].spaceRev,
        repos: all.map(([did, w]) =>
          w.removed
            ? { $type: 'com.atproto.space.defs#repoRemoved', repo: did, spaceRev: w.spaceRev }
            : { $type: 'com.atproto.space.defs#repoWrite', repo: did, repoRev: w.repoRev, data: lexToJson(w.data as never), spaceRev: w.spaceRev },
        ),
      })
    }
    const r = repos.get(repo!)
    if (!r) return answer(400, { error: 'RepoNotFound', message: 'no repo' })
    const commit = commitOf(r)
    const asked = parseMacRequest(req.headers.get('accept-signature') ?? undefined, COMMIT_MAC_PROFILE)!
    const { headers } = createCommitMacHeaders(commit, { ...asked, sharedSecret: decapsulate(kems.get(repo!)!, asked.keyShare) })
    if (method === 'getRepo') {
      const sorted = [...r.records].sort(([a], [b]) => (a < b ? -1 : 1))
      const star = writeRepoStar(commit, (async function* () {
        for (const [path, { value }] of sorted) yield { collection: path.split('/')[0], rkey: path.split('/')[1], bytes: encode(value) }
      })() as never)
      const parts: Uint8Array[] = []
      for await (const p of star) parts.push(p)
      return new Response(Buffer.concat(parts), { status: 200, headers: { ...headers, 'content-type': 'application/vnd.dasl.star' } })
    }
    if (method === 'listRepoOps') {
      const since = url.searchParams.get('since') ?? ''
      const ops = r.ops.filter((o) => o.rev > since).map((o) => {
        const now = r.records.get(`${o.collection}/${o.rkey}`)
        return { ...o, ...(now && now.cid.toString() === o.cid ? { value: lexToJson(now.value) } : {}) }
      })
      return answer(200, { ops, commit: lexToJson(commit as never) }, headers)
    }
    return answer(501, { error: 'MethodNotImplemented', message: method })
  }

  /** The helper's Spaces over this space, for whichever accounts call it. */
  const spaces = () =>
    new Spaces({ stateDir: '/nonexistent', fetch, plcDirectoryUrl: 'https://plc.test', inboxReaders: [] }, {
      sessionKey: async () => 'key',
      session: async (did: string) => ({
        did,
        fetchHandler: (path: string, init: RequestInit) => {
          const headers = new Headers(init.headers)
          headers.set('x-session', did)
          return fetch(new URL(path, 'https://pds.test'), { ...init, headers })
        },
      }),
    } as never)

  /** What a host answers when nothing is wrong with it, for a fault to change. */
  const honest = (req: Request) => serve(req, true)

  return Object.assign(host, { spaces, honest })
}

export const post = (text: string, at = '2026-12-22T00:00:00.000Z'): LexMap => ({ $type: POST, text, createdAt: at })
