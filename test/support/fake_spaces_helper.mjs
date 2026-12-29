// A stand-in for the Spaces helper (priv/spaces_helper/at_mcp-spaces.mjs)
// speaking the same JSON-RPC lines, for AtMcp's own tests. It holds one
// session whose access token is `tok-<n>`, n counting the refreshes, with a
// real P-256 DPoP key so proto_rune can sign its proofs. The first token
// expires `FAKE_FIRST_TTL` seconds after it is issued (default 10, inside
// AtMcp's margin), every later one in an hour. Each call is appended to the
// file `FAKE_LOG`, one JSON line, so a test can see what AtMcp asked.
import { createInterface } from 'node:readline'
import { generateKeyPairSync, createHash } from 'node:crypto'
import { appendFileSync, writeFileSync, mkdirSync, existsSync, readFileSync, unlinkSync } from 'node:fs'

// A version per content, as a real record's cid is: a write changes it.
const keyedCid = (record) => 'bafykeyed' + createHash('sha256').update(JSON.stringify(record)).digest('hex').slice(0, 12)

const { privateKey } = generateKeyPairSync('ec', { namedCurve: 'P-256' })
const dpopJwk = privateKey.export({ format: 'jwk' })
let n = 1
let issuedTtl = Number(process.env.FAKE_FIRST_TTL ?? 10)
const did = process.env.FAKE_DID ?? 'did:plc:oauthagentxxxxxxxxxxxxxx'
const spaces = new Set()
let inboxReaders = []
// The inbox's members, as the helper would list them.
const inboxMembers = new Set()
// The scope the session was last logged in with.
let currentScope = 'atproto transition:generic'

// As the PDS grants it: the agent routes' permission set expanded into one
// rpc permission naming every method.
const agentMethods = ['acceptTransfer', 'createAgent', 'deleteAgent', 'enrollKey', 'listAgents', 'offerTransfer', 'revokeSessions', 'rotatePassword']
const expandSets = (scope) =>
  scope.replace(/include:town\.delve\.authManageAgents\?aud=(\S+)/g, (_, aud) =>
    `rpc?${agentMethods.map((m) => `lxm=town.delve.agent.${m}`).join('&')}&aud=${aud}`)
// A session from before at_mcp asked for these methods by name, where a
// test says so (withhold_methods).
const withholdMethods = (scope) =>
  (fixture().withhold_methods ?? []).reduce((s, m) => s.split(' ').filter((t) => !t.includes(`.${m}?`)).join(' '), scope)
const written = []
// This account's own agent space (key self): the town made it at approval,
// unless a test says it hasn't (`agent_space_missing`); made here once
// space.create makes it.
const ownAgentSpaceMade = (space) =>
  spaces.has(space) || (fixture().existing ?? []).includes(space) || (!fixture().agent_space_missing && space === `at:space/${did}/town.delve.space.agent/self`)
const keyed = new Map()
// How many times each fixture record has been read, for one that changes.
const recordReads = new Map()

// As the account asked for, when a call names one (an agent signing in
// with its own key, say).
const creds = (as) => ({
  did: as ?? did,
  // Another account's says whose it is, so a stand-in PDS can tell.
  accessToken: as && as !== did ? `tok-${n}@${as}` : `tok-${n}`,
  dpopJwk,
  serviceUrl: process.env.FAKE_SERVICE ?? 'https://pds.invalid',
  issuer: 'https://pds.invalid',
  scope: currentScope,
  expiresAt: new Date(Date.now() + issuedTtl * 1000).toISOString(),
})

// An agent whose principal hasn't endorsed it yet, where a test says so: its
// key signs nothing in, as the helper says it.
const waits = () => {
  if (fixture().login_waits) throw { class: 'refused', code: 'pending_approval', status: 403, message: "This agent's join is waiting for its principal to endorse it (AccountPendingApproval)." }
}

const methods = {
  'oauth.credentials': (p) => {
    waits()
    // A helper whose saved sign-in can't be read now, where a test says so.
    if (fixture().credentials_unknown) throw { class: 'indeterminate', code: 'session_unreadable', message: 'no session could be read' }
    // An account with no session of its key here (an app password alone),
    // where a test says so: the helper's own answer for it.
    if ((fixture().no_session_dids ?? []).includes(p.did)) throw { class: 'auth_refused', code: 'no_session', message: `no OAuth session is held for ${p.did}` }
    // One whose PDS says that it is stopped: with the PDS's status, as the
    // helper passes it on (oauth.ts), unlike a key refused as invalid_token.
    if ((fixture().stopped_dids ?? []).includes(p.did)) throw { class: 'auth_refused', code: 'key_refused', status: 400, message: "the PDS refused this account's login key (AgentStopped): This agent was stopped by its principal" }
    // An agent whose key the PDS refuses, where a test says so.
    if ((fixture().refused_dids ?? []).includes(p.did)) throw { class: 'auth_refused', code: 'key_refused', message: "the PDS refused this account's login key (invalid_token)" }
    if (p.relogin?.scope && currentScope === 'atproto transition:generic') {
      currentScope = withholdMethods(p.relogin.scope)
      if (fixture().login_extra_scope) currentScope = `${currentScope} ${fixture().login_extra_scope}`
    }
    if (p.refresh) {
      n++
      issuedTtl = 3600
    }
    // A sign-in for a wider scope the PDS refused, where a test says so: the
    // session it has is answered, with why.
    const widen = fixture().widen_refused
    return widen ? { ...creds(p.did), widenRefused: widen } : creds(p.did)
  },
  'oauth.login': async (p) => {
    // A login that takes a while, or one the PDS limits, where a test says so.
    waits()
    const f = fixture()
    if (f.login_delay_ms) await new Promise((r) => setTimeout(r, f.login_delay_ms))
    if (f.login_error) throw { class: 'refused', code: f.login_error, status: 429, message: 'the PDS is limiting sign-ins' }
    // A PDS may grant the set unexpanded, where a test says so
    // (unexpanded_sets): only the methods asked by name show then.
    currentScope = fixture().unexpanded_sets ? (p.scope ?? currentScope) : expandSets(p.scope ?? currentScope)
    // A PDS that withholds the agent routes asked for, where a test says so.
    if (fixture().withhold_agent_routes) currentScope = currentScope.split(' ').filter((t) => !t.includes('town.delve.agent')).join(' ')
    currentScope = withholdMethods(currentScope)
    // A session signed in by an earlier release, holding more than this one
    // asks for, where a test says so (login_extra_scope): 0.5.1's rpc mode
    // asked for deleteAgent by name.
    if (fixture().login_extra_scope) currentScope = `${currentScope} ${fixture().login_extra_scope}`
    return { did, scope: currentScope, expiresAt: null }
  },
  // A one-off sign-in (delete_agent's, for deleteAgent): its own scope and
  // token, never the account's session (currentScope stays). A PDS that
  // withholds a method asked for, where a test says so (once_withhold).
  'oauth.loginOnce': async (p) => {
    // A one-off sign-in that got no answer, where a test says so.
    if (fixture().once_login_unknown) throw { class: 'indeterminate', code: 'authorize_unknown', message: 'the PDS did not answer the sign-in' }
    let scope = fixture().unexpanded_sets ? p.scope : expandSets(p.scope)
    for (const m of fixture().once_withhold ?? []) scope = scope.split(' ').filter((t) => !t.includes(`.${m}?`)).join(' ')
    n++
    // Bound to the login key (approve_key's): only the key's public part.
    const { d, ...publicJwk } = dpopJwk
    return { ...creds(), handle: `once-${n}`, accessToken: `once-tok-${n}`, scope, ...(p.bindLoginKey ? { dpopJwk: publicJwk } : {}) }
  },
  // Service auth minted in the helper with a one-off session bound to the
  // login key; a refusal where a test says so (service_auth_once_refused).
  'oauth.serviceAuthOnce': (p) => {
    const refusal = fixture().service_auth_once_refused
    if (refusal) throw { class: 'refused', code: 'service_auth_refused', status: 400, message: `Home PDS service-token issuance failed: ${refusal}` }
    if (fixture().service_auth_once_unknown) throw { class: 'indeterminate', code: 'service_auth_unknown', status: 503, message: 'Home PDS service-token issuance failed: HTTP 503' }
    return { token: `once.${p.handle}.${p.lxm.split('.').pop()}` }
  },
  'oauth.endOnce': (p) => ({ ended: true }),
  // This account's own session, and those of the DIDs a test says this
  // installation holds one for.
  'oauth.status': (p) => {
    const asked = p?.did ?? did
    // This account's own session gone, where a test says so (unheld).
    if (asked === did && fixture().unheld) return { did: asked, held: false }
    return { did: asked, held: asked === did || (fixture().held ?? []).includes(asked) }
  },
  'oauth.approveFor': (p) => ({ approved: true, delivered: true, status: 200 }),
  // A browser sign-in: the link, then the account the address it ended on
  // signs in as (`signs_in_as` where a test says so).
  'oauth.begin': (p) => ({ url: `https://pds.invalid/oauth/authorize?request_uri=urn:${p.did}`, expiresInSeconds: 600 }),
  'oauth.finish': (p) => ({ did: fixture().signs_in_as ?? did, scope: currentScope, expiresAt: null }),
  // An outside app's request, as the authorization server previews it; the
  // login hint from the URL's own hint= parameter, for tests.
  'oauth.previewApp': (p) => ({
    clientId: 'https://app.example/client-metadata.json',
    clientName: 'Example app',
    clientUri: 'https://app.example',
    scope: 'atproto transition:generic space:town.delve.space.feed?authority=*&action=read',
    redirectUri: 'https://app.example/callback',
    loginHint: new URL(p.authorizationUrl).searchParams.get('hint'),
  }),
  // getRecord's proof, as FAKE_FIXTURE's `verify` says for each principal.
  'record.verify': (p) => {
    const v = (fixture().verify ?? {})[p.did]
    if (v === 'ProofInvalid') throw { class: 'refused', code: 'ProofInvalid', message: 'proof does not hold' }
    if (v === 'KeyUnreadable') throw { class: 'refused', code: 'KeyUnreadable', message: "the signing key isn't one whose proofs can be checked" }
    if (!v) throw { class: 'indeterminate', code: 'transport', message: 'no answer' }
    return v
  },
  // The helper's own check, with the protocol's scope parser.
  'scope.readOnlySpaces': async (p) => {
    const { readOnlySpaces } = await import(new URL('../../spaces_helper/src/scopes.ts', import.meta.url))
    return readOnlySpaces(p.scope ?? '', p.types ?? [], p.authority)
  },
  'oauth.approveApp': (p) => ({ callbackUrl: `${p.redirectUri}?code=fake-code&iss=x` }),
  'space.get': (p) => {
    // As lex-space's SpaceManager: only the space's authority opens it.
    const authority = String(p.space).split('/')[1]
    if (authority && authority !== did && (fixture().existing ?? []).includes(p.space)) {
      throw { class: 'refused', code: 'TypeError', message: `Only the space authority (${authority}) can manage ${p.space}` }
    }
    // Its policy, where a test gives one (fixture.policies, by space).
    if (spaces.has(p.space) || (fixture().existing ?? []).includes(p.space)) return { space: p.space, policy: (fixture().policies ?? {})[p.space] ?? {} }
    throw { class: 'refused', code: 'SpaceNotFound', message: 'no such space' }
  },
  'space.delegationToken': (p) => {
    // A session without a scope on the space's type, as a PDS refuses it,
    // where a test says so (scope_checked).
    const [, authority, type] = p.space.split('/')
    // Another authority's space is read only with an any-authority token
    // that reads: `action=read`, or no collection limit. A token that only
    // writes one collection there (a request) gives no delegation.
    const reads = (t) => {
      const q = new URLSearchParams(t.split('?')[1] ?? '')
      const cols = q.getAll('collection')
      const acts = q.getAll('action')
      return q.getAll('authority').includes('*') && (acts.length === 0 || acts.includes('read')) && (acts.includes('read') || cols.length === 0 || cols.includes('*'))
    }
    const covers = (t) => t.startsWith(`space:${type}?`) && (authority === did || reads(t))
    if (fixture().scope_checked && !currentScope.split(' ').some(covers)) {
      // As the live PDS names it (xrpc-server's ScopeMissingError, 403).
      throw { class: 'refused', code: fixture().scope_refusal ?? 'ScopeMissingError', status: 403, message: `Missing required scope "space:${type}"` }
    }
    // This account's own spaces exist once made; another authority's (a
    // group's) are taken to exist.
    if (p.space.startsWith(`at:space/${did}/`) && !spaces.has(p.space)) {
      throw { class: 'refused', code: 'SpaceNotFound', message: 'no such space' }
    }
    return { space: p.space, token: `dtok-${Date.now()}` }
  },
  // A personal space that does not exist until space.create makes it.
  'space.create': (p) => {
    // Made meanwhile (by the town PDS at approval, or another session):
    // there now, and the make refused as the PDS refuses it.
    if (fixture().create_refused === 'SpaceAlreadyExists') {
      spaces.add(`at:space/${did}/${p.type}/${p.skey ?? 'self'}`)
      throw { class: 'refused', code: 'SpaceAlreadyExists', status: 400, message: 'Space already exists' }
    }
    // A test's answers for the makes in turn (the first, then the next…).
    const queued = fixture().create_answers
    if (queued) {
      const n = (globalThis.__creates = (globalThis.__creates ?? 0) + 1)
      const code = queued[Math.min(n, queued.length) - 1]
      if (code === 'ScopeMissingError') throw { class: 'refused', code, status: 403, message: `Missing required scope "space:${p.type}?manage=create"` }
      if (code === 'InternalServerError') throw { class: 'indeterminate', code, status: 500, message: 'boom' }
    }
    if (fixture().create_refused === 'ScopeMissingError') {
      throw { class: 'refused', code: 'ScopeMissingError', status: 403, message: `Missing required scope "space:${p.type}?authority=${did}&skey=self&action=read_self&manage=create"` }
    }
    if (fixture().create_refused) throw { class: 'refused', code: fixture().create_refused, message: 'refused' }
    spaces.add(`at:space/${did}/${p.type}/${p.skey ?? 'self'}`)
    return { space: `at:space/${did}/${p.type}/${p.skey ?? 'self'}`, members: [] }
  },
  'space.records.create': (p) => {
    const space = typeof p.space === 'string' ? p.space : `at:space/${did}/${p.space.type}/${p.space.skey ?? 'self'}`
    // Another authority's state space a test describes: made, or not yet.
    const known = fixture().existing
    if (known && space.includes('/town.delve.space.agent/') && !space.startsWith(`at:space/${did}/`)) {
      if (!known.includes(space)) throw { class: 'refused', code: 'SpaceNotFound', message: 'no such space' }
      return { uri: `${space}/${did}/${p.collection}/${p.rkey}`, cid: 'bafycopied' }
    }
    // A space of its own (its own state space) exists once made, or where a
    // test says the town made it (`existing`).
    if (space.startsWith(`at:space/${did}/town.delve.space.agent/`) && !ownAgentSpaceMade(space)) {
      throw { class: 'refused', code: 'SpaceNotFound', message: 'no such space' }
    }
    // A write the host can't take now, for a key a test names (a pass cut short).
    if (p.rkey && (fixture().unavailable_keys ?? []).includes(p.rkey)) throw { class: 'indeterminate', code: 'Unavailable', status: 503, message: 'host busy' }
    // A record already at the key asked for.
    if (p.rkey && written.some((w) => w.space === space && w.collection === p.collection && w.rkey === p.rkey)) {
      throw { class: 'refused', code: 'RecordAlreadyExists', status: 400, message: 'record exists' }
    }
    const rkey = p.rkey ?? `3kfake${written.length}`
    written.push({ rkey, record: p.record, space, collection: p.collection })
    return { uri: `${space}/${did}/${p.collection}/${rkey}`, cid: 'bafyfake' }
  },
  // As the PDS answers: records with their key and CID, and no URI. A space
  // that isn't the account's is refused for a missing scope.
  // A listing of this account's spaces, filtered by type: none.
  // A listing of this account's spaces, filtered by type: the fixture's
  // spaces_list (the groups' members spaces it wrote in), else none.
  'space.list': (p) => ({
    spaces: (fixture().spaces_list ?? []).filter((s) => !p.type || s.split('/')[2] === p.type).map((s) => ({ space: s })),
  }),
  'space.records.list': (p) => {
    const space = typeof p.space === 'string' ? p.space : `at:space/${did}/${p.space.type}/${p.space.skey ?? 'self'}`
    // Another account's records a test lists there (a group's space index),
    // by space and collection.
    const listed = (fixture().lists ?? {})[`${space} ${p.collection ?? "*"}`]
    if (listed) return { records: listed }
    // A space whose host doesn't answer now, where a test says so.
    if ((fixture().unreadable ?? []).includes(space)) throw { class: 'indeterminate', code: 'Unavailable', status: 503, message: 'host down' }
    // A space a test says isn't there (an agent's own, on a PDS without them).
    if ((fixture().missing ?? []).includes(space)) throw { class: 'refused', code: 'SpaceNotFound', message: 'no such space' }
    // Another authority's state space a test describes: this account's own
    // records there, from its own repository, which stay readable after the
    // space is gone, as the Spaces proposal has it.
    const known = fixture().existing
    if (known && space.includes('/town.delve.space.agent/') && !space.startsWith(`at:space/${did}/`)) {
      // An old space that refuses this account now, where a test says so.
      if ((fixture().refuse_list ?? []).includes(space)) throw { class: 'refused', code: 'Forbidden', status: 403, message: 'not a member' }
      return { records: (fixture().own ?? {})[space] ?? [] }
    }
    // A group's feed: this account's own records there, from its own repository.
    if (space.includes('/town.delve.space.feed/')) {
      return {
        records: written
          .filter((w) => w.space === space)
          .map(({ rkey, record, collection }) => ({ collection, rkey, cid: 'bafyfake', value: record })),
      }
    }
    // Its own agent space: what this helper wrote there, newest first, of
    // the collection asked for; none until the space is made.
    if (space.startsWith(`at:space/${did}/town.delve.space.agent/self`)) {
      if (!ownAgentSpaceMade(space)) throw { class: 'refused', code: 'SpaceNotFound', message: 'no such space' }
      return {
        records: written
          .filter((w) => w.space === space && (!p.collection || w.collection === p.collection))
          .reverse()
          .map(({ rkey, record, collection }) => ({ collection, rkey, cid: keyedCid(record), value: record })),
      }
    }
    // Its own spaces, and its state space under its principal.
    if (!space.startsWith(`at:space/${did}/`) && !space.endsWith(`/town.delve.space.agent/${did}`)) {
      throw { class: 'refused', code: 'ScopeMissingError', status: 403, message: `Missing required scope "space:${space}"` }
    }
    return { records: written.map(({ rkey, record }) => ({ collection: p.collection, rkey, cid: 'bafyfake', value: record })) }
  },
  // Records kept under a key (put, get, delete): a member's confirmation in
  // a group's members space, say. FAKE_REFUSE_PUT refuses every put.
  'space.records.put': (p) => {
    if (process.env.FAKE_REFUSE_PUT) throw { class: 'refused', code: 'Forbidden', status: 403, message: 'not a member' }
    // A members-space confirmation the PDS refuses, where a test says so.
    if (fixture().refuse_confirmation && p.collection === 'org.atgrp.confirmation') throw { class: 'refused', code: 'Forbidden', status: 403, message: 'confirmation refused' }
    const known = fixture().existing
    if (known && String(p.space).includes('/town.delve.space.agent/') && !String(p.space).startsWith(`at:space/${did}/`) && !known.includes(p.space)) {
      throw { class: 'refused', code: 'SpaceNotFound', message: 'no such space' }
    }
    keyed.set(`${p.space} ${p.collection} ${p.rkey}`, p.record)
    // A record of its own agent space, replaced where it was written.
    const mine = written.find((w) => w.space === p.space && w.collection === p.collection && w.rkey === p.rkey)
    if (mine) mine.record = p.record
    return { uri: `${p.space}/${did}/${p.collection}/${p.rkey}`, cid: keyedCid(p.record) }
  },
  'space.records.get': (p) => {
    // Its host is down, where a test says so.
    if (fixture().record_reads_down) throw { class: 'indeterminate', code: 'Unavailable', status: 503, message: 'host down' }
    const uri = `${p.space}/${p.repo ?? did}/${p.collection}/${p.rkey}`
    // Its own agent space, not made yet: no such space.
    if (String(p.space).startsWith(`at:space/${did}/town.delve.space.agent/self`) && !ownAgentSpaceMade(p.space)) {
      throw { class: 'refused', code: 'SpaceNotFound', message: 'no such space' }
    }
    // A space whose host can't be reached (the helper's guard refused it,
    // or it didn't answer), where a test says so.
    if ((fixture().unreachable ?? []).includes(p.space)) {
      throw { class: 'indeterminate', code: 'TypeError', message: "Couldn't reach the space's host." }
    }
    // A generic NotFound for a record, where a test says so.
    if ((fixture().not_found ?? []).includes(uri)) {
      throw { class: 'refused', code: 'NotFound', status: 404, message: 'not found' }
    }
    // A space this account may not read, where a test says so.
    if ((fixture().deny ?? []).includes(p.space)) {
      throw { class: 'refused', code: 'ScopeMissingError', status: 403, message: `Missing required scope "space:${p.space}"` }
    }
    // Another account's record a test puts there (the fixture's records, by
    // URI, with its cid), or one this helper wrote. A list is the record as
    // each read finds it, one read after another, the last staying: a
    // record that changes between reads.
    const given = (fixture().records ?? {})[uri]
    if (Array.isArray(given)) {
      const n = recordReads.get(uri) ?? 0
      recordReads.set(uri, n + 1)
      const now = given[Math.min(n, given.length - 1)]
      return { uri, cid: now.cid, value: now.value }
    }
    if (given) return { uri, cid: given.cid, value: given.value }
    const record = keyed.get(`${p.space} ${p.collection} ${p.rkey}`) ??
      written.find((w) => w.space === p.space && w.collection === p.collection && w.rkey === p.rkey && (p.repo ?? did) === did)?.record
    if (!record) throw { class: 'refused', code: 'RecordNotFound', status: 400, message: 'no such record' }
    return { uri, cid: keyedCid(record), value: record }
  },
  'space.records.delete': (p) => {
    // Deleted elsewhere between a listing and this delete, where a test says so.
    if (fixture().delete_missing) throw { class: 'refused', code: 'RecordNotFound', status: 400, message: 'no such record' }
    // An old space's host that is down, where a test says so.
    if (fixture().refuse_delete) throw { class: 'indeterminate', code: 'Unavailable', status: 503, message: 'host down' }
    keyed.delete(`${p.space} ${p.collection} ${p.rkey}`)
    const at = written.findIndex((w) => w.rkey === p.rkey && w.space === p.space)
    if (at >= 0) written.splice(at, 1)
    return {}
  },
  // Calls as a group: each answered as written. FAKE_GROUP_REFUSE, or the
  // fixture's group_refuse, names an error the host gives instead.
  'group.act': (p) => {
    const refuse = process.env.FAKE_GROUP_REFUSE ?? fixture().group_refuse
    // A refusal after the first `group_refuse_after` calls went through.
    if (refuse && fixture().group_refuse_after > 0 && p.calls.length > fixture().group_refuse_after) {
      const f = fixture()
      throw {
        class: f.group_refuse_class ?? 'refused',
        code: refuse,
        message: f.group_refuse_message ?? 'refused',
        // As many as went through, or a count a test gives.
        completed: f.group_refuse_completed ?? f.group_refuse_after,
      }
    }
    if (refuse) {
      // As the helper words a group host's refusal: "<method> answered <status> <error>: <its words>".
      const f = fixture()
      // A status of null: a refusal the host never answered (its name doesn't resolve).
      const status = 'group_refuse_status' in f ? (f.group_refuse_status ?? undefined) : 400
      throw { class: 'refused', code: refuse, status, message: f.group_refuse_message ?? 'refused' }
    }
    // A record the group writes is there to read back, as on the host,
    // unless the fixture says the host answers without applying it.
    if (!fixture().group_drop_writes) {
      for (const c of p.calls) {
        if (c.method === 'com.atproto.space.putRecord') keyed.set(`${c.body.space} ${c.body.collection} ${c.body.rkey}`, c.body.record)
      }
    }
    return {
      results: p.calls.map((c) => ({
        uri: `${c.body.space ?? 'at:space/x'}/${c.body.repo ?? 'x'}/${c.body.collection ?? 'x'}/${c.body.rkey ?? '3kgroupfake'}`,
        cid: 'bafygroup',
      })),
    }
  },
  'space.records.clear': (p) => ({}),
  'space.all': (p) => {
    const f = fixture()
    // A space whose host the helper's guard refuses (an address that isn't
    // public), where a test says so: nothing was sent.
    if ((f.host_refused ?? []).includes(p.space)) {
      throw { class: 'refused', code: 'host_refused', message: "at_mcp didn't connect to private.example.org: Hostname resolved to non-unicast address. A host named by a DID document is reached only over https at a public address; nothing was sent." }
    }
    // A space this account may not read (a former member's), or one cut off
    // past the read's limit, where a test says so.
    if ((f.deny ?? []).includes(p.space)) {
      throw { class: 'refused', code: 'ScopeMissingError', status: 403, message: `Missing required scope "space:${p.space}"` }
    }
    const more = (f.more ?? []).includes(p.space)
    const given = (f.all ?? {})[p.space]
    // The writers a read of a publicWrite space couldn't read (`untrusted`:
    // the real helper's readWriters) or a group's (`members`: readMembers),
    // where a test says so.
    const gaps = p.untrusted || p.members ? (f.all_gaps ?? {})[p.space] : undefined
    if (given) return { records: given, more, ...(gaps ?? {}) }
    // This account's own inbox: not there until it is made.
    if (p.space === `at:space/${did}/org.atgrp.inbox/self` && !spaces.has(p.space) && !(f.existing ?? []).includes(p.space)) {
      throw { class: 'refused', code: 'SpaceNotFound', message: 'no such space' }
    }
    // A group's members space, which every member reads: empty unless given.
    if (p.space.endsWith('/org.atgrp.members/self')) return { records: [], more }
    if (!p.space.startsWith(`at:space/${did}/`)) {
      throw { class: 'refused', code: 'ScopeMissingError', status: 403, message: `Missing required scope "space:${p.space}"` }
    }
    return { records: [], more: false }
  },
  // Keys: a made-up did:key per file, and a proof that echoes what it binds.
  'key.generate': (p) => {
    writeFileSync(p.keyFile, '{}', { mode: 0o600 })
    return { didKey: `did:key:zDnaeFake${Buffer.from(p.keyFile).toString('hex').slice(-12)}`, jkt: 'jkt' }
  },
  'key.prove': (p) => ({ proof: 'proof:' + JSON.stringify({ iss: p.iss, sub: p.sub, aud: p.aud, lxm: p.lxm }) }),
  // As the helper: the readers are added once, when the inbox is made.
  // FAKE_FIXTURE's inbox_readers_refused: a sign-in that can make the inbox
  // but not list the reader (its scope can't update the inbox).
  'inbox.ensure': (p) => {
    // An agent whose principal hasn't approved it yet: its PDS refuses it.
    if (fixture().inbox_ensure_pending) {
      throw { class: 'refused', code: 'AccountPendingApproval', status: 403, message: 'account is pending approval' }
    }
    const uri = `at:space/${did}/org.atgrp.inbox/self`
    const created = !spaces.has(uri)
    spaces.add(uri)
    const missing = inboxReaders.filter((r) => !inboxMembers.has(r))
    if (!p.vetoed && (created || p.addReaders) && missing.length) {
      if (fixture().inbox_readers_refused) {
        return { space: uri, created, readers: inboxReaders, added: [], listed: [], readersRefused: 'scope does not allow updating this space' }
      }
      if (fixture().inbox_readers_added_unknown) {
        // Listed, but the answer was lost.
        for (const r of missing) inboxMembers.add(r)
        throw { class: 'indeterminate', code: 'socket_hang_up', message: 'socket hang up' }
      }
      if (fixture().inbox_readers_unknown) {
        // An answer that says neither: thrown, as the helper does.
        throw { class: 'indeterminate', code: 'socket_hang_up', message: 'socket hang up' }
      }
      for (const r of missing) inboxMembers.add(r)
      return { space: uri, created, readers: inboxReaders, added: missing, listed: inboxReaders }
    }
    const listed = inboxReaders.filter((r) => inboxMembers.has(r))
    return { space: uri, created, readers: inboxReaders, added: [], listed }
  },
  // The account takes a member off its inbox (the reader, say).
  'space.members.remove': (p) => {
    for (const m of p.members ?? []) inboxMembers.delete(m.did ?? m)
    return { members: [...inboxMembers].map((d) => ({ did: d })) }
  },
  'space.members.list': (p) => ({ members: [...inboxMembers].map((d) => ({ did: d })) }),
  // For tests: the account's inbox gone, as if deleted, so the next is new.
  'test.inbox.forget': (p) => {
    spaces.delete(`at:space/${did}/org.atgrp.inbox/self`)
    inboxMembers.clear()
    return {}
  },
  'init': (p) => {
    inboxReaders = p.inboxReaders ?? []
    return { protocol: 1, version: 'fake' }
  },
}

// The file FAKE_FIXTURE names, read at each call: what a test says a
// method answers.
function fixture() {
  const file = process.env.FAKE_FIXTURE
  return file && existsSync(file) ? JSON.parse(readFileSync(file, 'utf8')) : {}
}

const rl = createInterface({ input: process.stdin })
rl.on('line', async (line) => {
  const msg = JSON.parse(line)
  if (process.env.FAKE_LOG) appendFileSync(process.env.FAKE_LOG, JSON.stringify({ method: msg.method, params: msg.params }) + '\n')
  // The file FAKE_DIE names holds a method: its next call kills this helper
  // before it answers, as a crash would, and the file goes.
  if (process.env.FAKE_DIE && existsSync(process.env.FAKE_DIE) && readFileSync(process.env.FAKE_DIE, 'utf8') === msg.method) {
    unlinkSync(process.env.FAKE_DIE)
    process.exit(1)
  }
  let out
  try {
    // FAKE_FIXTURE's not_implemented: the methods a host without Spaces has
    // no such method for, answered as a pre-Spaces PDS answers them.
    if ((fixture().not_implemented ?? []).includes(msg.method))
      throw { class: 'indeterminate', code: 'MethodNotImplemented', status: 501, message: 'Method Not Implemented' }
    // FAKE_FIXTURE's errors: a method answered with a given error.
    const err = (fixture().errors ?? {})[msg.method]
    if (err) throw { class: err.class ?? 'refused', code: err.code, status: err.status, message: err.message ?? err.code }
    const fn = methods[msg.method]
    if (!fn) throw { class: 'refused', code: 'unknown_method', message: msg.method }
    out = { jsonrpc: '2.0', id: msg.id, result: await fn(msg.params ?? {}) }
  } catch (e) {
    out = { jsonrpc: '2.0', id: msg.id, error: { code: -32000, message: e.message, data: { class: e.class, code: e.code, status: e.status, completed: e.completed } } }
  }
  process.stdout.write(JSON.stringify(out) + '\n')
})
rl.on('close', () => process.exit(0))
