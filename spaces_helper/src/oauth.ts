// OAuth sessions per account, approved by the account's own login key.
//
// at_mcp is a loopback public client (`http://localhost?...`), so it needs no
// hosted metadata. An authorization is approved the way Welcome Mat's
// agent-authorization extension describes: fetch the authorize URL without
// credentials and read the JSON preview; check in code that it is exactly
// the request this helper made; then fetch it again signed with the login key.
// That signed fetch is the login and the consent, and the PDS answers with
// the redirect carrying the code, which goes to the client's `callback()`.
//
// The helper is the only holder of each session's refresh token. at_mcp asks
// for `credentials` (the access token and the session's DPoP key) and signs
// its own requests with them; it asks again when the token nears expiry or a
// request is refused as an invalid token.
import {
  NodeOAuthClient,
  OAuthResponseError,
  type NodeSavedSession,
  type NodeSavedState,
  type OAuthSession,
} from '@atproto/oauth-client-node'
import { buildAtprotoLoopbackClientId } from '@atproto/oauth-types'
import { JoseKey } from '@atproto/jwk-jose'
import type { JWK } from 'jose'
import { createHash, randomBytes } from 'node:crypto'
import { authRefused, HelperError, indeterminate, refused, unreached } from './errors.ts'
import { dpopProof, loadKey, type LoginKey, publicPart, sessionKey, wmToken } from './keys.ts'
import { FileStore, MemoryStore } from './store.ts'
import { SignInBudget } from './signin_budget.ts'
import type { Log } from './log.ts'
import { withFileLock } from './lock.ts'
import { join } from 'node:path'
import { within } from './toolheader.ts'

export const REDIRECT_URI = 'http://127.0.0.1/callback'
const PENDING_MS = 10 * 60 * 1000

export type OAuthConfig = {
  stateDir: string
  fetch: typeof globalThis.fetch
  log: Log
  plcDirectoryUrl?: string
  handleResolver?: string
  allowHttp?: boolean
  tosHash?: string
  /** How many signed authorizes this process sends per window (`SignInBudget`). */
  signInBudget?: { max?: number; windowMs?: number; dayMax?: number }
}

export type Credentials = {
  did: string
  accessToken: string
  dpopJwk: Record<string, unknown>
  serviceUrl: string
  issuer: string
  scope: string
  expiresAt: string | null
  /** Set when signing in again for a new scope was refused: why. */
  widenRefused?: string
}

export type Relogin = { account: string; keyFile: string; scope: string; priority?: boolean }

const scopeSet = (s: string) => new Set(s.split(/\s+/).filter(Boolean))
const sameScopes = (a: string, b: string) => {
  const x = scopeSet(a)
  const y = scopeSet(b)
  return x.size === y.size && [...x].every((s) => y.has(s))
}

/** How long a refused sign-in for a new scope waits before it is tried again. */
const WIDEN_RETRY_MS = 60 * 60 * 1000
const WIDEN_SOON_MS = 60 * 1000

// A PDS's refusal as at_mcp says it to the agent: server-written text, so
// one line, no control characters, at most 400 characters.
const said = (text: string) => {
  const flat = text.replace(/[\u0000-\u001f\u007f-\u009f\u2028\u2029]+/g, ' ').trim()
  return flat.length > 400 ? `${flat.slice(0, 399)}…` : flat
}

// How long a one-off session (`loginOnce`) lives unused before it is revoked.
const ONCE_MS = 120_000

export class OAuthSessions {
  readonly sessions: FileStore<NodeSavedSession>
  // The scope each account's session was asked for, which its loopback
  // client's id is made from. The scope granted can be other text (a
  // permission set spelled out), and as another client the PDS refuses the
  // session's refresh and answers its revoke 200 having revoked nothing.
  readonly asked: FileStore<{ scope: string }>
  // Browser sign-ins begun to be finished by another process (`begin` with
  // persist): by state, each with its own PKCE and DPoP state, 0600.
  readonly persisted: FileStore<{ scope: string; did: string; url: string; at: number; state: NodeSavedState | undefined }>
  /** Called with the account's DID whenever it gets a new session (a login). */
  onNewSession: (did: string) => void = () => {}
  #clients = new Map<string, NodeOAuthClient>()
  /** Every signed authorize this process sends takes a slot here first. */
  budget: SignInBudget
  // The DIDs whose session last failed to refresh, so that is logged once.
  #refreshFailing = new Set<string>()
  // The last refresh of each DID that failed without the server refusing
  // it (a lost answer, a timeout, a 5xx): when and why. Its token may have
  // been spent at the server all the same, so a session deleted after it
  // says so.
  #refreshUnknown = new Map<string, { at: string; cause: string; count: number; mono: number }>()
  // When each DID last logged in again after refreshes with no answer: at
  // most once per UNKNOWN_RELOGIN_EVERY_MS, so an outage of its PDS (5xx,
  // 429, no answer) doesn't spend the sign-in budget at every call.
  #unknownRelogin = new Map<string, number>()
  /** UNKNOWN_HOLD_MS, shorter in tests. */
  unknownHoldMs = UNKNOWN_HOLD_MS
  // Why each DID's session was deleted or lost, and when: kept until it
  // gets a new session, so `status` (and at_mcp's words to the account)
  // can say the session ended and why, not that there never was one.
  readonly losses: FileStore<{ at: string; cause: string }>
  // Sign-ins a person approves in a browser (`begin`), by their state, until
  // `finish` takes the address they ended on. In memory: a pending sign-in
  // lives only in the process that began it, for at most PENDING_MS.
  #pending = new Map<
    string,
    { scope: string; did: string; url: URL; at: number; client: NodeOAuthClient; sessions: MemoryStore<NodeSavedSession> }
  >()

  constructor(readonly config: OAuthConfig) {
    this.sessions = new FileStore(`${config.stateDir}/oauth-sessions.json`)
    this.asked = new FileStore(`${config.stateDir}/oauth-session-scopes.json`)
    this.persisted = new FileStore(`${config.stateDir}/oauth-pending-sign-ins.json`)
    this.losses = new FileStore(`${config.stateDir}/oauth-session-losses.json`)
    this.budget = new SignInBudget(
      config.signInBudget?.max,
      config.signInBudget?.windowMs,
      undefined,
      undefined,
      config.signInBudget?.dayMax,
    )
  }

  // One client per scope, since a loopback client's id carries its scope.
  client(scope: string): NodeOAuthClient {
    const known = this.#clients.get(scope)
    if (known) return known
    const client = this.#make(scope, this.sessions, new MemoryStore<NodeSavedState>(), true)
    this.#clients.set(scope, client)
    return client
  }

  // The client `did`'s session was issued to: made from the scope it was
  // asked for. A session saved before that was kept falls back to the
  // granted scope, which is the same text unless the server expanded it.
  async #clientFor(did: string, saved: NodeSavedSession): Promise<NodeOAuthClient> {
    const asked = await this.asked.get(did)
    return this.client(asked?.scope ?? saved.tokenSet.scope)
  }

  // A client for `scope` keeping its sessions and pending requests in the
  // stores given: the shared session file for logins, or stores of a single
  // browser sign-in's own until it is known to be the account asked for.
  #make(
    scope: string,
    sessionStore: { get(k: string): Promise<NodeSavedSession | undefined>; set(k: string, v: NodeSavedSession): Promise<void>; del(k: string): Promise<void> },
    stateStore: MemoryStore<NodeSavedState>,
    shared = false,
    dpopKey?: JoseKey,
  ): NodeOAuthClient {
    const clientId = buildAtprotoLoopbackClientId({
      scope,
      redirect_uris: [REDIRECT_URI],
    })
    const client = new NodeOAuthClient({
      clientMetadata: {
        client_id: clientId,
        redirect_uris: [REDIRECT_URI],
        scope,
        response_types: ['code'],
        grant_types: ['authorization_code', 'refresh_token'],
        token_endpoint_auth_method: 'none',
        application_type: 'native',
        dpop_bound_access_tokens: true,
      },
      stateStore,
      sessionStore,
      // A fetch that fails throws a TypeError ("fetch failed"), and the
      // client deletes a session whose refresh threw any TypeError, as an
      // invalid stored session (session-getter.js, isInvalidSessionError).
      // Its own requests wrap that, but the identity lookups a refresh makes
      // first may not: a network failure is never a reason to drop a session
      // (#476), so none reaches the client as a TypeError.
      fetch: networkFailuresApart(this.config.fetch),
      // Every session the client deletes from the shared file is said, with
      // why, and kept as a loss (#476): before, the only trace was the file.
      ...(shared ? { onSessionDeleted: (sub: string, cause: unknown) => this.#deleted(sub, cause) } : {}),
      allowHttp: this.config.allowHttp,
      plcDirectoryUrl: this.config.plcDirectoryUrl,
      handleResolver: this.config.handleResolver,
      runtimeImplementation: {
        // A refresh token is good for one refresh, and several at_mcp
        // processes may share this state folder: the client's refresh lock
        // is a lock file there.
        //
        // Every refresh of the shared session file goes through here,
        // whichever path asked for it: `credentials`, or the session's own
        // fetch inside a Spaces call (#476). So a refresh that gets no
        // answer is said, kept and held here, once, for all of them.
        //
        // A refresh is never part of a tool call, even one a Spaces call
        // made during it sets off: its requests carry no At-Mcp-Tool
        // (toolheader.ts).
        requestLock: (name: string, fn: () => unknown) =>
          within(undefined, () => {
            const locked = () => withFileLock(join(this.config.stateDir, 'locks'), `oauth:${name}`, async () => fn())
            return shared ? this.#guardRefresh(name.replace(REFRESH_LOCK_PREFIX, ''), locked) : locked()
          }),
        // Every session's DPoP key is P-256 (ES256): at_mcp signs its own
        // requests with it (proto_rune's DPoP signs ES256 only), and atproto
        // OAuth requires servers to take ES256. Left to itself the client
        // takes the first algorithm the server lists, which may be ES256K.
        createKey: (algs: string[]) => {
          if (!algs.includes('ES256')) {
            throw new Error(`the authorization server does not take ES256 DPoP proofs (${algs.join(', ')})`)
          }
          return dpopKey ?? JoseKey.generate(['ES256'])
        },
        getRandomValues: randomBytes,
        digest: (bytes: Uint8Array, algorithm: { name: string }) =>
          createHash(algorithm.name).update(bytes).digest(),
      },
    } as ConstructorParameters<typeof NodeOAuthClient>[0])
    return client
  }

  /**
   * Starts a sign-in a person approves in a browser, for an account with no
   * login key here (one on any host): the authorization URL to open. The
   * browser ends on REDIRECT_URI, which loads nothing on a server; `finish`
   * takes that address.
   */
  async begin({ account, did, scope, persist = false }: { account: string; did: string; scope: string; persist?: boolean }) {
    if (persist) await this.dropExpiredPersisted()
    for (const [state, p] of this.#pending) {
      if (Date.now() - p.at > PENDING_MS) {
        this.#pending.delete(state)
        await p.client.abortRequest(p.url).catch(() => {})
      }
    }
    // A client of this sign-in's own: its session stays here until it is
    // known to be `did`'s, so a person who chooses another account in the
    // browser touches no session another account holds.
    const sessions = new MemoryStore<NodeSavedSession>()
    const states = new MemoryStore<NodeSavedState>()
    const client = this.#make(scope, sessions, states)
    let url: URL
    try {
      url = await client.authorize(account, { scope })
    } catch (err) {
      const cause = (err as { cause?: Error }).cause
      throw refused('authorize_failed', `could not start an authorization for ${account}: ${(err as Error).message}${cause ? ` (${cause.message})` : ''}`)
    }
    const [state, ...more] = await states.keys()
    if (!state || more.length > 0) {
      await client.abortRequest(url).catch(() => {})
      throw indeterminate('state_unknown', 'the sign-in could not be started: start it again')
    }
    const at = Date.now()
    if (persist) {
      // Finished by another process (`at_mcp-accounts login --finish`): the
      // sign-in's state, its PKCE verifier and DPoP key included, is kept in
      // a file only this user reads, for at most PENDING_MS, and taken out
      // of it, once, by the finish.
      const saved = await states.get(state)
      await this.persisted.set(state, { scope, did, url: url.toString(), at, state: saved })
    } else {
      this.#pending.set(state, { scope, did, url, at, client, sessions })
    }
    return { url: url.toString(), expiresInSeconds: PENDING_MS / 1000 }
  }

  /**
   * Persisted sign-ins past PENDING_MS are dropped, finished or not: at
   * start, at each persisted begin and at each finish, so none outlives
   * its time on disk while the helper runs.
   */
  async dropExpiredPersisted() {
    const now = Date.now()
    await this.persisted.prune((p) => !p || now - p.at > PENDING_MS)
  }

  // A sign-in another process began and persisted, taken out of the file
  // (once: a second finish with the same address finds nothing), as the
  // pending sign-in this process would hold.
  async #takePersisted(state: string) {
    // Taken in one locked read and write, so two finishes can't both have it.
    const p = await this.persisted.take(state)
    if (!p) return undefined
    const sessions = new MemoryStore<NodeSavedSession>()
    const states = new MemoryStore<NodeSavedState>()
    if (p.state) await states.set(state, p.state)
    const client = this.#make(p.scope, sessions, states)
    return { scope: p.scope, did: p.did, url: new URL(p.url), at: p.at, client, sessions }
  }

  /**
   * Finishes a sign-in `begin` started, from the address the browser ended
   * on. Only REDIRECT_URI with the state of a pending sign-in from this
   * process, under PENDING_MS old, is taken; anything else is refused and
   * nothing is exchanged.
   */
  async finish({ url: given }: { url: string }) {
    let url: URL
    try {
      url = new URL(String(given).trim())
    } catch {
      throw refused('not_a_redirect', 'that is not an address: paste the whole address the browser ended on')
    }
    const expected = new URL(REDIRECT_URI)
    if (url.origin !== expected.origin || url.pathname !== expected.pathname) {
      throw refused('not_a_redirect', `that is not the address the sign-in ends on (${REDIRECT_URI}?...)`)
    }
    const state = url.searchParams.get('state') ?? ''
    const pending = this.#pending.get(state) ?? (state ? await this.#takePersisted(state) : undefined)
    await this.dropExpiredPersisted()
    if (!state || !pending) throw refused('not_pending', 'that address is not from the sign-in started here: start it again')
    this.#pending.delete(state)
    const { client } = pending
    if (Date.now() - pending.at > PENDING_MS) {
      await client.abortRequest(pending.url).catch(() => {})
      throw refused('expired', 'that sign-in was started more than 10 minutes ago: start it again')
    }
    const error = url.searchParams.get('error')
    if (error) {
      await client.abortRequest(pending.url).catch(() => {})
      throw refused('denied', `the sign-in wasn't approved (${error}${url.searchParams.get('error_description') ? `: ${url.searchParams.get('error_description')}` : ''})`)
    }
    let session: OAuthSession
    try {
      ;({ session } = await client.callback(url.searchParams, { redirect_uri: REDIRECT_URI }))
    } catch (err) {
      throw refused('callback_failed', `the sign-in couldn't be finished: ${(err as Error).message}`)
    }
    // Another account than the one asked for: its new session is revoked,
    // and nothing is kept.
    if (session.did !== pending.did) {
      await session.signOut().catch(() => {})
      throw refused('wrong_account', `the browser signed in as ${session.did}, not ${pending.did}: nothing was kept; sign in again as the account asked for`)
    }
    const saved = await pending.sessions.get(session.did)
    if (!saved) throw indeterminate('session_missing', 'the sign-in finished, but its session could not be read: start it again')
    await this.asked.set(session.did, { scope: pending.scope })
    await this.sessions.set(session.did, saved)
    await this.#renewed(session.did)
    const info = await session.getTokenInfo(false)
    this.config.log('info', 'oauth sign-in approved in a browser', { did: session.did, scope: info.scope })
    return { did: session.did, scope: info.scope, expiresAt: info.expiresAt?.toISOString() ?? null }
  }

  /** Logs `account` in with the key at `keyFile`, for `scope`. */
  async login({ account, keyFile, scope, priority = false }: Relogin) {
    const session = await this.#signIn(this.client(scope), { account, keyFile, scope, priority })
    await this.asked.set(session.did, { scope })
    // A new session has a new DPoP key: anything holding the old one goes.
    await this.#renewed(session.did)
    // Signed in: agent authorization is on again for it.
    this.#off.delete(session.did)
    const info = await session.getTokenInfo(false)
    this.config.log('info', 'oauth login approved by the account key', {
      did: session.did,
      scope: info.scope,
    })
    return { did: session.did, scope: info.scope, expiresAt: info.expiresAt?.toISOString() ?? null }
  }

  // One-off sessions (`loginOnce`), by handle: kept in memory only, never
  // in the shared session file, and revoked at their server by `endOnce`
  // or after ONCE_MS, whichever comes first.
  #once = new Map<string, { did: string; server: OAuthSession['server']; session: OAuthSession; serviceUrl: string; tokens: (string | undefined)[]; timer: NodeJS.Timeout }>()

  /**
   * A sign-in with the account's key for `scope` that replaces nothing: its
   * session stays in memory, apart from the account's saved one, for one
   * use (minting service auth for a route the account's own session
   * doesn't hold, such as deleteAgent), and is revoked by `endOnce`, or
   * after ONCE_MS. Answers its credentials and a handle.
   *
   * With `bindLoginKey`, its DPoP key is the login key itself, so its
   * token's `jkt` is the login key's: the PDS mints approveKey's service
   * auth (a hand-over of an agent's account) only from a first-party
   * session or such an own key session, where every request proves the
   * login key, not just the sign-in. Its credentials then carry only the
   * key's public part, and its service auth is minted here
   * (`serviceAuthOnce`): the login key never leaves the helper.
   */
  async loginOnce({ account, keyFile, scope, priority = false, bindLoginKey = false }: Relogin & { bindLoginKey?: boolean }) {
    const sessions = new MemoryStore<NodeSavedSession>()
    const dpopKey = bindLoginKey ? await sessionKey(keyFile) : undefined
    const client = this.#make(scope, sessions, new MemoryStore<NodeSavedState>(), false, dpopKey)
    const session = await this.#signIn(client, { account, keyFile, scope, priority })
    const saved = await sessions.get(session.did)
    if (!saved) throw indeterminate('no_session', `the one-off session for ${session.did} disappeared`)
    const handle = randomBytes(12).toString('base64url')
    const timer = setTimeout(() => void this.endOnce(handle), ONCE_MS)
    timer.unref?.()
    const { tokenSet, dpopJwk } = saved
    const serviceUrl = tokenSet.aud.replace(/\/+$/, '')
    // The refresh token first: it ends the whole grant.
    const tokens = [tokenSet.refresh_token, tokenSet.access_token]
    this.#once.set(handle, { did: session.did, server: session.server, session, serviceUrl, tokens, timer })
    this.config.log('info', 'oauth one-off login approved by the account key', { did: session.did, scope: tokenSet.scope, boundToLoginKey: bindLoginKey })
    const jwk = dpopJwk as unknown as Record<string, unknown>
    return {
      handle,
      did: session.did,
      accessToken: tokenSet.access_token,
      dpopJwk: bindLoginKey ? (publicPart(jwk as unknown as JWK) as unknown as Record<string, unknown>) : jwk,
      serviceUrl,
      issuer: tokenSet.iss,
      scope: tokenSet.scope,
      expiresAt: tokenSet.expires_at ?? null,
    }
  }

  /**
   * Service auth for `lxm` at `aud`, minted with the one-off session
   * `handle` (`com.atproto.server.getServiceAuth`, for 60 s), here, so a
   * session whose DPoP key is the login key never needs it outside the
   * helper. A refusal is the PDS's; no answer is indeterminate.
   */
  async serviceAuthOnce({ handle, aud, lxm }: { handle: string; aud: string; lxm: string }): Promise<{ token: string }> {
    const once = this.#once.get(handle)
    if (!once) throw refused('once_ended', 'that one-off sign-in has ended: nothing was minted')
    const query = new URLSearchParams({ aud, lxm, exp: String(Math.floor(Date.now() / 1000) + 60) })
    const failed = 'Home PDS service-token issuance failed: '
    let res: Response
    try {
      res = await once.session.fetchHandler(`/xrpc/com.atproto.server.getServiceAuth?${query}`, { method: 'GET', redirect: 'manual' })
    } catch (err) {
      throw indeterminate('service_auth_unreached', failed + unreached(once.serviceUrl, err))
    }
    const body = (await res.json().catch(() => undefined)) as { token?: unknown; error?: unknown; message?: unknown } | undefined
    if (res.ok) {
      const token = body?.token
      if (typeof token === 'string' && token.length <= 16_384 && /^[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$/.test(token)) return { token }
      throw refused('service_auth_invalid', 'Home PDS did not return a service token; nothing was sent with it.')
    }
    const why = said(String(body?.message ?? body?.error ?? `HTTP ${res.status}`))
    if (res.status === 401) throw authRefused('service_auth_refused', failed + why, { status: res.status })
    if (res.status < 500) throw refused('service_auth_refused', failed + why, { status: res.status })
    throw indeterminate('service_auth_unknown', failed + why, { status: res.status })
  }

  /**
   * Deletes the one-off session's own account (`town.delve.agent.deleteSelf`),
   * over that session itself: the PDS takes it only from an OAuth session
   * bound to the account's live login key, which never leaves the helper, so
   * no service token can carry it. Only ever the session's own DID.
   * The PDS's refusals keep their XRPC names as the code
   * (RootCredentialRequired, AgentStopped, HasAgents, SoleGroupAdmin,
   * GroupCheckUnavailable, MethodNotImplemented); a 5xx or no answer is
   * indeterminate: the account may be gone.
   */
  async deleteSelfOnce(handle: string): Promise<{ deleted: true }> {
    const once = this.#once.get(handle)
    if (!once) throw refused('once_ended', 'that one-off sign-in has ended: nothing was sent')
    const failed = 'Deleting the account failed: '
    let res: Response
    try {
      res = await once.session.fetchHandler('/xrpc/town.delve.agent.deleteSelf', {
        method: 'POST',
        redirect: 'manual',
        headers: { 'content-type': 'application/json' },
        body: JSON.stringify({ did: once.did }),
      })
    } catch (err) {
      throw indeterminate('delete_unreached', failed + unreached(once.serviceUrl, err))
    }
    const body = (await res.json().catch(() => undefined)) as { error?: unknown; message?: unknown } | undefined
    if (res.ok) return { deleted: true }
    const name = typeof body?.error === 'string' && /^[A-Za-z]{1,64}$/.test(body.error) ? body.error : undefined
    const why = said(String(body?.message ?? body?.error ?? `HTTP ${res.status}`))
    if (res.status === 401 && name !== 'RootCredentialRequired') throw authRefused(name ?? 'delete_refused', failed + why, { status: res.status })
    if (res.status < 500) throw refused(name ?? 'delete_refused', failed + why, { status: res.status })
    throw indeterminate(name ?? 'delete_unknown', failed + why, { status: res.status })
  }

  /** Revokes a one-off session at its server and forgets it. */
  async endOnce(handle: string): Promise<{ ended: boolean }> {
    const once = this.#once.get(handle)
    if (!once) return { ended: false }
    this.#once.delete(handle)
    clearTimeout(once.timer)
    // Revoked at the revocation endpoint itself, not through signOut, which
    // swallows a failed revoke. Tried twice: a session left live at its
    // server holds a route no session should keep (deleteAgent). Its tokens
    // are forgotten here either way, and the access token lapses at expiry.
    const revoke = async () => {
      for (const token of once.tokens) if (token) await once.server.request('revocation', { token })
    }
    await revoke()
      .catch(() => revoke())
      .catch((err: Error) => {
        this.config.log('error', 'revoking a one-off session at its server failed twice; it lapses when its tokens expire', { did: once.did, cause: said(err.message) })
      })
    return { ended: true }
  }

  // The signed authorize with the account's key, and its callback: the
  // session `client` keeps in its store.
  async #signIn(client: NodeOAuthClient, { account, keyFile, scope, priority = false }: Relogin) {
    const key = await loadKey(keyFile)
    // Held by the budget: send nothing, not even the unsigned requests
    // before the signed one (the PDS limits those too).
    this.budget.check(priority)
    let url: URL
    try {
      url = await client.authorize(account, { scope })
    } catch (err) {
      // The client's OAuthResponseError (on the error or its cause) holds
      // the PDS's answer: its Retry-After is read as for a signed authorize.
      const answer = [err, (err as { cause?: unknown }).cause].find(
        (e): e is { response: Response } => (e as { response?: unknown })?.response instanceof Response,
      )?.response
      if (answer?.status === 429) throw this.#limited(answer)
      if (/\b429\b|rate.?limit/i.test(String((err as Error).message))) {
        // A limit said without the answer's headers: the budget's default wait.
        const retryAfter = this.budget.limited(null)
        throw indeterminate('rate_limited', `the PDS is limiting sign-ins from this address (HTTP 429); retry after ${retryAfter} s`, { retryAfter, status: 429 })
      }
      const cause = (err as { cause?: Error }).cause
      // The PDS's status, when it answered: a 4xx is its refusal; none (a
      // network failure) or a 5xx may go another time.
      throw refused('authorize_failed', `could not start an authorization for ${account}: ${(err as Error).message}${cause ? ` (${cause.message})` : ''}`, answer ? { status: answer.status } : undefined)
    }
    const code = await this.approve(url, key, {
      clientId: client.clientMetadata.client_id,
      redirectUri: REDIRECT_URI,
      scope,
      account,
      priority,
    })
      .then((location) => location.searchParams)
      .catch(async (err) => {
        await client.abortRequest(url).catch(() => {})
        throw err
      })
    const { session } = await client.callback(code, { redirect_uri: REDIRECT_URI })
    return session
  }

  /**
   * The preview, the check and the signed fetch. Answers the callback's
   * parameters. Nothing is signed unless the preview names exactly this
   * client, this redirect, these scopes and this account.
   */
  async approve(
    url: URL,
    key: LoginKey,
    expected: {
      clientId: string
      scope: string
      /**
       * Other scopes the request may ask instead of `scope`, each compared
       * as a set (`sameScopes`): exactly one of them, never a superset.
       */
      orScopes?: string[]
      account: string
      /** The exact redirect, for this helper's own client. */
      redirectUri?: string
      /** For another client's request: the origin its redirect must be on. */
      redirectOrigin?: string
      /** An operator's sign-in: not held by this process's own budget (`SignInBudget.take`). */
      priority?: boolean
    },
  ): Promise<URL> {
    // Held by the budget: send nothing, not even the preview. login()
    // checks before its own unsigned requests; approveFor and approveApp
    // come straight here.
    this.budget.check()
    // A host that can't be reached is said in plain words: nothing was
    // signed or sent.
    const fetch: typeof this.config.fetch = async (input, init) => {
      try {
        return await this.config.fetch(input, init)
      } catch (err) {
        if (err instanceof HelperError) throw err
        throw indeterminate('transport', `${unreached(String(input), err)} Nothing was signed or sent.`)
      }
    }
    const preview = await fetch(url, {
      headers: { accept: 'application/json' },
      redirect: 'manual',
    })
    if (preview.status === 429) throw this.#limited(preview)
    const type = preview.headers.get('content-type') ?? ''
    if (!preview.ok || !type.includes('application/json')) {
      throw refused(
        'signed_authorize_unsupported',
        `the authorization server at ${url.origin} gave no JSON preview (HTTP ${preview.status}); it does not offer agent authorization by key`,
      )
    }
    const body = (await preview.json()) as { consent_request?: Record<string, unknown> }
    const req = body.consent_request ?? {}
    const mismatches: string[] = []
    if (req.client_id !== expected.clientId) mismatches.push('client_id')
    if (expected.redirectUri != null && req.redirect_uri !== expected.redirectUri) mismatches.push('redirect_uri')
    if (expected.redirectOrigin != null) {
      let origin: string | undefined
      try {
        origin = new URL(String(req.redirect_uri)).origin
      } catch {}
      if (origin !== expected.redirectOrigin) mismatches.push('redirect_uri')
    }
    const allowed = [expected.scope, ...(expected.orScopes ?? [])]
    if (typeof req.scope !== 'string' || !allowed.some((s) => sameScopes(req.scope as string, s))) mismatches.push('scope')
    // Signing in by key alone (`account` is the PDS's URL, as pairing does
    // before the account's DID is known): the PDS finds the account from the
    // key, so the request must name no account at all.
    if (isServiceUrl(expected.account)) {
      if (req.login_hint != null) mismatches.push('login_hint')
    } else if (req.login_hint != null && req.login_hint !== expected.account) mismatches.push('login_hint')
    if (mismatches.length) {
      throw refused(
        'preview_mismatch',
        `the authorization preview differs from the request this helper made (${mismatches.join(', ')}); nothing was signed`,
        { mismatches },
      )
    }

    let nonce = preview.headers.get('dpop-nonce') ?? undefined
    for (let attempt = 0; attempt < 2; attempt++) {
      // The PDS counts every signed authorize against the address, a refused
      // one too: none is sent past this process's budget.
      this.budget.take(expected.priority)
      const token = await wmToken(key, url.origin, { tosHash: this.config.tosHash })
      const proof = await dpopProof(key, 'GET', url, { accessToken: token, nonce })
      const res = await fetch(url, {
        headers: { authorization: `DPoP ${token}`, dpop: proof, accept: 'application/json' },
        redirect: 'manual',
      })
      if (res.status >= 300 && res.status < 400) {
        const location = res.headers.get('location')
        if (!location) throw indeterminate('no_redirect', 'the consent answer had no Location')
        const params = new URL(location).searchParams
        if (params.get('error')) {
          throw refused('consent_denied', `the authorization server answered ${params.get('error')}: ${params.get('error_description') ?? ''}`.trim())
        }
        return new URL(location)
      }
      if (res.status === 429) throw this.#limited(res)
      const err = (await res.json().catch(() => ({}))) as { error?: string; error_description?: string }
      if (res.status === 401 && err.error === 'use_dpop_nonce' && attempt === 0) {
        nonce = res.headers.get('dpop-nonce') ?? nonce
        continue
      }
      if (res.status === 401 && err.error === 'tos_changed') {
        throw refused('tos_changed', 'the service changed its terms; the key must consent to them again before it can authorize anything')
      }
      // The refusals of the account itself go by the error's name, whatever
      // the HTTP status the PDS answers it with (a 400 AgentStopped or
      // invalid_token is the key's refusal too, never a failed consent).
      // A deactivated principal's agent is paused, not revoked: its key and
      // sessions work again once that account is reactivated.
      if (err.error === 'AgentPaused') {
        throw refused('AgentPaused', err.error_description ?? "This agent is paused: its principal's account is deactivated")
      }
      // A stopped account's key: the PDS says who stopped it and since when
      // (AgentStopped's description, a plain stop's or a Replace key's),
      // which at_mcp names and quotes in its refusal. Still the key's
      // refusal (key_refused): the key doesn't sign in until the stop is
      // lifted, so at_mcp holds off signing in again as for any refused key.
      if (err.error === 'AgentStopped') {
        const said = (err.error_description ?? '').replace(/\s+/g, ' ').slice(0, 400)
        throw authRefused(
          'key_refused',
          `the PDS refused this account's login key (AgentStopped): ${said}`,
          { error: err.error, description: err.error_description, status: res.status },
        )
      }
      // An agent whose join waits for its principal's endorsement: not a
      // stopped or replaced key. The first sign-in after the endorsement
      // completes the join, so this is a wait, not a refusal of the key.
      if (err.error === 'AccountPendingApproval') {
        throw refused(
          'pending_approval',
          "This agent's join is waiting for its principal to endorse it (AccountPendingApproval). Once they have, its operator runs at_mcp-accounts setup NAME --resume (or reload), and the sign-in that follows completes the join.",
          { error: err.error },
        )
      }
      // An unknown or revoked key (a Replace key revokes it).
      if (err.error === 'invalid_token' || res.status === 401 || res.status === 403) {
        throw authRefused(
          'key_refused',
          `the PDS refused this account's login key (${err.error ?? res.status}). Its principal may have stopped the agent or replaced its key, or its server's operators may have taken the account down; it can't log in again until that is undone (a stopped agent is started again; a replaced key is asked for with request-key)`,
          { error: err.error, description: err.error_description },
        )
      }
      throw indeterminate('consent_failed', `the consent fetch answered HTTP ${res.status} ${err.error ?? ''}`.trim())
    }
    throw indeterminate('consent_failed', 'the consent fetch kept asking for a new DPoP nonce')
  }

  /**
   * Approves another client's pending request for this account (an
   * app's read grant, such as the town AppView's on the account's inbox)
   * with the account's login key: the same preview, check and signed
   * fetch as its own sign-in. Nothing is signed unless the preview names
   * exactly `clientId`, exactly one of `scope` / `scopes` (each compared
   * as a set, never a superset), this account, and a redirect on
   * `clientId`'s own origin. Then the redirect is fetched, so the app's
   * callback gets its code.
   */
  async approveFor({
    keyFile,
    account,
    authorizationUrl,
    clientId,
    scope,
    scopes,
  }: { keyFile: string; account: string; authorizationUrl: string; clientId: string; scope?: string; scopes?: string[] }) {
    // The scopes at_mcp approves for this app: `scope`, or any one of
    // `scopes`, each exactly (as a set, in any order). An empty one would
    // match an empty preview: never taken.
    const allowed = [scope, ...(Array.isArray(scopes) ? scopes : [])].filter(
      (s): s is string => typeof s === 'string' && s.trim() !== '',
    )
    if (allowed.length === 0) throw refused('preview_mismatch', 'no scope to approve was given; nothing was signed', { mismatches: ['scope'] })
    const url = new URL(authorizationUrl)
    if (url.searchParams.get('client_id') !== clientId) {
      throw refused('preview_mismatch', 'the request is not from the app at_mcp approves; nothing was signed', {
        mismatches: ['client_id'],
      })
    }
    const key = await loadKey(keyFile)
    const location = await this.approve(url, key, {
      clientId,
      scope: allowed[0],
      orScopes: allowed.slice(1),
      account,
      redirectOrigin: new URL(clientId).origin,
    })
    let delivered: Response
    try {
      delivered = await this.config.fetch(location, { redirect: 'manual' })
    } catch (err) {
      // Signed, but its code never reached the app: it holds no grant.
      throw indeterminate(
        'callback_failed',
        `${unreached(location, err)} The approval's code wasn't delivered, so nothing was sent to the app and it holds no grant.`,
      )
    }
    return { approved: true, delivered: delivered.status < 400, status: delivered.status }
  }

  /**
   * What an outside app's authorization request asks, as the authorization
   * server shows it (the JSON preview of agent authorization): its
   * client_id, the name and links its metadata gives, the scopes, the
   * redirect and the login hint. Signs nothing.
   */
  async previewApp({ authorizationUrl }: { authorizationUrl: string }) {
    const url = new URL(authorizationUrl)
    const res = await this.config.fetch(url, { headers: { accept: 'application/json' }, redirect: 'manual' })
    const type = res.headers.get('content-type') ?? ''
    if (!res.ok || !type.includes('application/json')) {
      throw refused(
        'signed_authorize_unsupported',
        `the authorization server at ${url.origin} gave no JSON preview (HTTP ${res.status}); it does not offer agent authorization by key`,
      )
    }
    const body = (await res.json()) as { consent_request?: Record<string, unknown> }
    const req = body.consent_request ?? {}
    const meta = (req.client_metadata ?? {}) as Record<string, unknown>
    return {
      clientId: req.client_id ?? null,
      clientName: meta.client_name ?? null,
      clientUri: meta.client_uri ?? null,
      scope: req.scope ?? null,
      redirectUri: req.redirect_uri ?? null,
      loginHint: req.login_hint ?? null,
    }
  }

  /**
   * Approves an outside app's request with the account's login key, only if
   * it is still exactly what was previewed (client, scope, redirect, and the
   * account), and answers the callback URL, which the agent hands back to
   * the app. The callback is not fetched here.
   */
  async approveApp({
    keyFile,
    account,
    authorizationUrl,
    clientId,
    scope,
    redirectUri,
  }: { keyFile: string; account: string; authorizationUrl: string; clientId: string; scope: string; redirectUri: string }) {
    const key = await loadKey(keyFile)
    const location = await this.approve(new URL(authorizationUrl), key, { clientId, scope, account, redirectUri })
    return { callbackUrl: location.toString() }
  }

  async #restore(did: string, refresh: boolean | 'auto'): Promise<OAuthSession> {
    const saved = await this.sessions.get(did)
    if (!saved) throw authRefused('no_session', `no OAuth session is held for ${did}`)
    // Getting the session (and refreshing it) is no part of a tool call,
    // whatever call it is for: no At-Mcp-Tool (toolheader.ts). The session
    // it answers makes the call's own requests in the caller's context.
    return within(undefined, async () => (await this.#clientFor(did, saved)).restore(did, refresh))
  }

  /**
   * The current access token and DPoP key, refreshed first when it is close
   * to expiry (or always, with `refresh`). When the session cannot be
   * refreshed and `relogin` is given, the key logs in again, quietly; only a
   * refusal of the key itself is `auth_refused`.
   */
  async credentials(did: string, { refresh = false, relogin }: { refresh?: boolean; relogin?: Relogin } = {}): Promise<Credentials> {
    // Agent authorization switched off on the server: nothing is tried
    // again for this account until its hold has passed (30 s, doubling to
    // 10 min), not a refresh nor a sign-in at every call and sweep.
    const off = this.#off.get(did)
    if (off && Date.now() < off.until && !relogin?.priority) throw this.#suspended(off)
    // A session asked for another scope than at_mcp asks for now (an
    // upgrade that needs more, say): signed in again with the key, once, so
    // the account holds what this release asks for. A refusal (the PDS
    // can't resolve a permission's lexicon, say) is said; a sign-in that
    // can't happen now keeps the session it has, and is tried at the next
    // call.
    if (relogin) await this.#widen(did, relogin)
    try {
      // One refresh at most: `restore` refreshes (always, with `refresh`;
      // else when the token is near expiry). Asking the session for its
      // token info again would refresh a second time, spending another
      // single-use token and doubling the chance of losing an answer (#476).
      await this.#restore(did, refresh ? true : 'auto')
      this.#refreshFailing.delete(did)
      this.#refreshUnknown.delete(did)
      this.#off.delete(did)
    } catch (err) {
      if (agentAuthorizationOff(err)) throw this.#suspended(this.#holdOff(did))
      // A refresh that failed without the server refusing it (no answer, a
      // timeout, a 5xx or 429, a lock not had in time) leaves the session
      // as it was, on disk: it is indeterminate, never "lost" (`#unknown`).
      // With a login key, a failure that keeps coming back (a metadata
      // document gone, an identity that no longer resolves) is not waited
      // out forever: after UNKNOWN_RELOGIN in a row (at the next), the key logs in again,
      // at most once per UNKNOWN_RELOGIN_EVERY_MS.
      let unknown = err instanceof HelperError && err.code === 'refresh_unknown' ? err : null
      if (!unknown && err instanceof HelperError && err.code !== 'no_session') throw err
      if (!unknown && transientRefreshFailure(err) && (await this.sessions.get(did))) unknown = this.#unknown(did, err)
      if (unknown) {
        const count = this.#refreshUnknown.get(did)?.count ?? 1
        const reloginNow =
          !!relogin && count > UNKNOWN_RELOGIN && performance.now() - (this.#unknownRelogin.get(did) ?? -Infinity) > UNKNOWN_RELOGIN_EVERY_MS
        if (!reloginNow) throw unknown
        this.#unknownRelogin.set(did, performance.now())
      }
      if (!relogin) {
        throw authRefused('session_lost', `the OAuth session for ${did} can no longer be refreshed (${describeFailure(err)}), and no login key was given to log in again`)
      }
      // Said once per run of failures, not at every call: again only after
      // a refresh has worked.
      if (!this.#refreshFailing.has(did)) {
        this.#refreshFailing.add(did)
        this.config.log('info', 'oauth session could not be refreshed; logging in again with the account key (said once until a refresh works again)', {
          did,
          cause: (err as Error).message,
        })
      }
      const again = await this.login(relogin).catch((e) => {
        throw agentAuthorizationOff(e) ? this.#suspended(this.#holdOff(did)) : e
      })
      this.#off.delete(did)
      if (again.did !== did) {
        throw refused('wrong_account', `the login key logged in as ${again.did}, not ${did}`)
      }
    }
    const saved = await this.sessions.get(did)
    if (!saved) throw indeterminate('no_session', `the session for ${did} disappeared`)
    const { tokenSet, dpopJwk } = saved
    return {
      did,
      accessToken: tokenSet.access_token,
      dpopJwk: dpopJwk as unknown as Record<string, unknown>,
      serviceUrl: tokenSet.aud.replace(/\/+$/, ''),
      issuer: tokenSet.iss,
      scope: tokenSet.scope,
      expiresAt: tokenSet.expires_at ?? null,
      ...(this.#widenFailed.get(did)?.refusal ? { widenRefused: this.#widenFailed.get(did)!.refusal } : {}),
    }
  }

  // Accounts whose sign-in for a new scope didn't happen: when to try
  // again, and why, when the PDS refused it (`refusal`, said to at_mcp).
  #widenFailed = new Map<string, { until: number; refusal?: string }>()
  // One sign-in for a new scope at a time per account: calls at once (a
  // start makes several) wait for it rather than each signing in.
  #widening = new Map<string, Promise<void>>()

  /**
   * Signs `did` in again with its key when the scope its session was asked
   * for isn't what at_mcp asks for now (an upgrade that needs more, or less),
   * once, before its credentials are answered. Never fails the call: the
   * session it has is kept when the sign-in doesn't happen. A refusal by the
   * PDS (4xx: a permission whose lexicon it can't resolve, say), or a sign-in
   * as another account, is held for an hour and said (`widenRefused`); a
   * failure that may pass (the network, a 5xx, the sign-in limit) is tried
   * again after a minute, or the limit's wait, and said only in the log. The
   * session it replaces is revoked, so its grant doesn't outlive it.
   */
  async #widen(did: string, relogin: Relogin): Promise<void> {
    const running = this.#widening.get(did)
    if (running) return running
    const run = this.#widenOnce(did, relogin).finally(() => this.#widening.delete(did))
    this.#widening.set(did, run)
    return run
  }

  async #widenOnce(did: string, relogin: Relogin): Promise<void> {
    const asked = await this.asked.get(did)
    if (!asked) return
    if (sameScopes(asked.scope, relogin.scope)) {
      // The session holds what is asked for now: nothing left to say.
      this.#widenFailed.delete(did)
      return
    }
    const held = this.#widenFailed.get(did)
    if (held && Date.now() < held.until) return
    // The session this sign-in replaces, with its server as its own client,
    // taken before the sign-in overwrites it: revoked once it has.
    const old = await this.sessions.get(did)
    const oldServer = old
      ? await this.#clientFor(did, old)
          .then((client) => client.restore(did, false))
          .then((session) => session.server)
          .catch(() => undefined)
      : undefined
    try {
      const again = await this.login(relogin)
      if (again.did !== did) throw refused('wrong_account', `the login key logged in as ${again.did}, not ${did}`)
      this.#widenFailed.delete(did)
      this.config.log('info', 'oauth session widened: signed in again for the scope this release asks for', { did })
    } catch (err) {
      const e = err as HelperError
      const status = Number(e.details?.status)
      const refusal =
        e instanceof HelperError && e.failureClass !== 'indeterminate' && (e.code !== 'authorize_failed' || (status >= 400 && status < 500))
      if (refusal) {
        this.#widenFailed.set(did, { until: Date.now() + WIDEN_RETRY_MS, refusal: said(e.message) })
        this.config.log('info', 'oauth session not widened for this release: the PDS refused the sign-in; keeping the session it has', { did, cause: said(e.message) })
      } else {
        const wait = Number(e.details?.retryAfter) > 0 ? Number(e.details?.retryAfter) * 1000 : WIDEN_SOON_MS
        this.#widenFailed.set(did, { until: Date.now() + wait })
        this.config.log('info', 'oauth session not widened yet: the sign-in could not be made now; keeping the session it has, and trying again soon', {
          did,
          cause: said((err as Error).message),
        })
      }
      return
    }
    if (old && oldServer) await this.#revokeOld(did, old, oldServer)
  }

  // The session a new sign-in replaced, revoked at its server as the client
  // it was issued to; a revoke that fails is logged, and the session is gone
  // here either way.
  async #revokeOld(did: string, old: NodeSavedSession, server: OAuthSession['server']): Promise<void> {
    try {
      for (const token of [old.tokenSet.refresh_token, old.tokenSet.access_token]) {
        if (token) await server.request('revocation', { token })
      }
    } catch (err) {
      this.config.log('warning', 'the session replaced by a new sign-in could not be revoked at its server', { did, cause: said((err as Error).message) })
    }
  }

  // Accounts held while agent authorization is off on their server.
  #off = new Map<string, { until: number; hold: number }>()

  #holdOff(did: string) {
    const previous = this.#off.get(did)
    const hold = previous ? Math.min(previous.hold * 2, OFF_CAP_MS) : OFF_FIRST_MS
    const held = { until: Date.now() + hold, hold }
    this.#off.set(did, held)
    return held
  }

  #suspended(held: { until: number }) {
    const retryAfter = Math.max(1, Math.ceil((held.until - Date.now()) / 1000))
    return refused(
      'AgentAuthorizationOff',
      `Agent authorization is off on this server: agent sessions are suspended. at_mcp tries this account again in ${retryAfter} s, and sends nothing meanwhile`,
      { retryAfter },
    )
  }

  // A 429: no signed authorize leaves this process until it has passed.
  #limited(res: Response) {
    const err = rateLimited(res)
    const waited = this.budget.limited((err.details?.retryAfter as number | null) ?? null)
    // A 429 that said no wait: the budget's own, said.
    if (err.details && err.details.retryAfter == null) {
      err.details.retryAfter = waited
      return indeterminate('rate_limited', `${err.message}; retry after ${waited} s`, err.details)
    }
    return err
  }

  async status(did: string) {
    const saved = await this.sessions.get(did)
    if (!saved) {
      const lost = await this.losses.get(did)
      return lost ? { did, held: false, lost } : { did, held: false }
    }
    return {
      did,
      held: true,
      scope: saved.tokenSet.scope,
      issuer: saved.tokenSet.iss,
      expiresAt: saved.tokenSet.expires_at ?? null,
    }
  }

  /**
   * Ends the session, dropped here either way, revoked as the client it was
   * issued to. A revoke is answered 200 whether or not anything was revoked
   * (RFC 7009), and a refresh refused can mean another client asked, so
   * `revoked` comes from three steps as the session's client: a refresh,
   * which shows this is the client the session was issued to and gives its
   * current tokens; the revoke of those; and a refresh with them, which must
   * be refused. true, it was; false, it still refreshed (that token is
   * revoked too); `unknown`, either refresh couldn't be made, so nothing was
   * shown. Never true on a revoke's answer alone.
   */
  async logout(did: string): Promise<{ did: string; held: false; revoked: boolean | 'unknown' }> {
    const saved = await this.sessions.get(did)
    if (!saved) return { did, held: false, revoked: false }
    const client = await this.#clientFor(did, saved)
    let revoked: boolean | 'unknown' = 'unknown'
    try {
      const { server } = await client.restore(did, false)
      const revoke = async (tokens: { refresh_token?: string; access_token?: string }) => {
        // The refresh token ends the whole grant; the access token too, for
        // a server that keeps them apart.
        for (const token of [tokens.refresh_token, tokens.access_token]) {
          if (!token) continue
          await server.request('revocation', { token }).catch((err: Error) => {
            this.config.log('warning', 'revoking the session at its server failed', { did, cause: err.message })
          })
        }
      }
      let current: { refresh_token?: string; access_token?: string } | undefined
      if (saved.tokenSet.refresh_token) {
        current = await server
          .request('token', { grant_type: 'refresh_token', refresh_token: saved.tokenSet.refresh_token })
          .catch((err: Error) => {
            this.config.log('warning', 'the session did not refresh as its own client before its revoke', { did, cause: err.message })
            return undefined
          })
      }
      if (!current) {
        // Not shown to be this client's, or no longer live: revoked all the
        // same where it can be, and said to be unknown.
        await revoke(saved.tokenSet)
      } else {
        await revoke(current)
        revoked = await this.#refused(server, current.refresh_token, did, revoke)
      }
    } catch (err) {
      this.config.log('warning', 'the session could not be revoked at its server; dropped locally', {
        did,
        cause: (err as Error).message,
      })
    }
    await this.sessions.del(did)
    await this.asked.del(did)
    await this.losses.del(did)
    this.config.log('info', 'oauth session dropped by logout', { did, revoked })
    return { did, held: false, revoked }
  }

  // Whether `refresh`, just revoked by the client it was issued to, no
  // longer refreshes. One that still works is revoked in turn.
  async #refused(
    server: OAuthSession['server'],
    refresh: string | undefined,
    did: string,
    revoke: (tokens: { refresh_token?: string; access_token?: string }) => Promise<void>,
  ): Promise<boolean | 'unknown'> {
    if (!refresh) return 'unknown'
    try {
      const fresh = await server.request('token', { grant_type: 'refresh_token', refresh_token: refresh })
      this.config.log('warning', 'the session still refreshed after its revoke', { did })
      await revoke(fresh)
      return false
    } catch (err) {
      if (err instanceof OAuthResponseError && err.error === 'invalid_grant') return true
      this.config.log('warning', 'whether the session was revoked could not be checked', { did, cause: (err as Error).message })
      return 'unknown'
    }
  }

  // A new session for `did` (a login, a browser sign-in): whatever ended
  // its last one is no longer the news.
  async #renewed(did: string) {
    this.#refreshUnknown.delete(did)
    await this.losses.del(did).catch(() => {})
    this.onNewSession(did)
  }

  // The client deleted `sub`'s session from the shared file: said, with
  // why (the error's class and message, never a token), and kept.
  async #deleted(sub: string, cause: unknown) {
    const unknown = this.#refreshUnknown.get(sub)
    this.#refreshUnknown.delete(sub)
    const why = describeFailure(cause) + (unknown ? `; an earlier refresh at ${unknown.at} got no answer (${unknown.cause}), so its server may have spent that token` : '')
    // The client says this too when it finds no session to refresh: one
    // another process (or an earlier failure here) deleted, already said.
    if (/deleted by another process/.test(errorMessage(cause))) {
      this.config.log('info', 'oauth session found already deleted', { did: sub, cause: why })
      return
    }
    this.config.log('warning', 'oauth session deleted: it signs in again to use Spaces', { did: sub, cause: why })
    await this.losses.set(sub, { at: new Date().toISOString(), cause: why }).catch(() => {})
  }

  // A refresh of `did`'s shared session, run under its lock (`#make`'s
  // requestLock). One that fails without the server refusing it, while the
  // session is still on disk, is `#unknown`. For UNKNOWN_HOLD_MS after
  // that, no other refresh of `did` is sent: a burst of calls right after
  // (an inbox sweep at start, an at_mcp recovery) would each present the
  // same, possibly spent, token. They answer refresh_unknown at once. The
  // first call after the hold refreshes again: if the server never took the
  // token, the session goes on; if it did, it is refused, and the session
  // ends, said as such. No client can recover a token whose answer was
  // lost (the PDS keeps no replay window).
  async #guardRefresh<T>(did: string, run: () => Promise<T>): Promise<T> {
    const last = this.#refreshUnknown.get(did)
    if (last && performance.now() - last.mono < this.unknownHoldMs) {
      throw indeterminate(
        'refresh_unknown',
        `the OAuth session for ${did} is held for a few seconds after a refresh that got no answer at ${last.at} (${last.cause}): it is kept, and the next call after that tries again`,
      )
    }
    try {
      const out = await run()
      this.#refreshUnknown.delete(did)
      return out
    } catch (err) {
      if (err instanceof HelperError) throw err
      if (transientRefreshFailure(err) && (await this.sessions.get(did).catch(() => undefined))) throw this.#unknown(did, err)
      throw err
    }
  }

  // A refresh of `did` that got no answer: kept (for the hold, the count
  // toward a new login, and the cause of a later deletion), logged, and
  // answered as `refresh_unknown`, with what failed as its cause.
  #unknown(did: string, err: unknown): HelperError {
    const cause = describeFailure(err)
    const count = (this.#refreshUnknown.get(did)?.count ?? 0) + 1
    this.#refreshUnknown.set(did, { at: new Date().toISOString(), cause, count, mono: performance.now() })
    this.config.log('warning', 'oauth session refresh failed without an answer from its server; the session is kept', { did, cause })
    const out = indeterminate(
      'refresh_unknown',
      `the OAuth session for ${did} couldn't be refreshed just now (${cause}). It is kept, and the next call tries again`,
    )
    Object.defineProperty(out, 'cause', { value: err })
    return out
  }

  /**
   * Which session `did` holds now, by its DPoP public key (a new sign-in,
   * in this process or another, makes a new one; a refresh keeps it), or
   * undefined with none.
   */
  async sessionKey(did: string): Promise<string | undefined> {
    const jwk = (await this.sessions.get(did))?.dpopJwk as { x?: string; y?: string } | undefined
    return jwk ? `${jwk.x}.${jwk.y}` : undefined
  }

  /**
   * Whether `origin` is the PDS of an account this helper holds a session
   * for: its own PDS, resolved from its DID when it signed in (the session's
   * `aud`), so the operator's, not one a stranger's DID document named.
   */
  async isOwnService(origin: string): Promise<boolean> {
    for (const saved of await this.sessions.values()) {
      try {
        if (new URL(saved.tokenSet.aud).origin === origin) return true
      } catch {}
    }
    return false
  }

  /** The session itself, for the Spaces calls. */
  session(did: string): Promise<OAuthSession> {
    return this.#restore(did, 'auto')
  }
}

/** An https (or, for a local stack, http) URL: a PDS, not a handle or DID. */
export function isServiceUrl(account: string): boolean {
  return /^https?:\/\//.test(account)
}

/**
 * Retry-After's seconds: a number of seconds, or an HTTP date (RFC 9110),
 * counted from `now`. Null when it says neither, or a time already past.
 */
// How long an account is held while agent authorization is off: 30 s
// first, doubling at each further refusal, up to 10 minutes.
const OFF_FIRST_MS = 30_000
// Refreshes in a row with no answer before an account with a login key logs
// in again instead (`credentials`).
const UNKNOWN_RELOGIN = 3
const UNKNOWN_RELOGIN_EVERY_MS = 10 * 60_000
// How long after a refresh with no answer no other refresh of that account
// is sent (`#guardRefresh`).
const UNKNOWN_HOLD_MS = 15_000
// The name the OAuth client gives each account's refresh lock
// (`@atproto-oauth-client-<did>`, session-getter.js): the hold is kept by
// DID, read from it. A test pins it against the library.
export const REFRESH_LOCK_PREFIX = /^@atproto-oauth-client-/
const OFF_CAP_MS = 10 * 60_000

// The server's agent kill switch (AgentAuthorizationOff), as a refresh, the
// pushed authorization request or the authorize answers it.
export function agentAuthorizationOff(err: unknown): boolean {
  for (let e: unknown = err, i = 0; e && i < 4; e = (e as { cause?: unknown }).cause, i++) {
    const x = e as { error?: unknown; code?: unknown; message?: unknown }
    if (x.error === 'AgentAuthorizationOff' || x.code === 'AgentAuthorizationOff') return true
    if (typeof x.message === 'string' && /Agent authorization is off/i.test(x.message)) return true
  }
  return false
}

export function retryAfterSeconds(value: string | null, now = Date.now()): number | null {
  if (value == null || value.trim() === '') return null
  const v = value.trim()
  if (/^\d+$/.test(v)) return Number(v) > 0 ? Number(v) : null
  const at = Date.parse(v)
  if (Number.isNaN(at)) return null
  const s = Math.ceil((at - now) / 1000)
  return s > 0 ? s : null
}

/**
 * RateLimit-Reset's seconds to wait. atproto services send the reset time
 * as a Unix timestamp (as @atproto/lex-rpc reads it); a small number is
 * read as seconds from now, as the IETF draft has it. Null when it is
 * neither, or already past.
 */
export function rateLimitResetSeconds(value: string | null, now = Date.now()): number | null {
  if (value == null || !/^\d+$/.test(value.trim())) return null
  const n = Number(value.trim())
  const s = n > 1e9 ? Math.ceil(n - now / 1000) : n
  return s > 0 ? s : null
}

/** A 429: the PDS limits signed authorizes per address. Says how long to wait, when it says. */
function rateLimited(res: Response) {
  const retryAfter = retryAfterSeconds(res.headers.get('retry-after')) ?? rateLimitResetSeconds(res.headers.get('ratelimit-reset'))
  // Indeterminate: the same sign-in may pass once the wait is over. The
  // status says the PDS answered so, not at_mcp's own budget.
  return indeterminate('rate_limited', `the PDS is limiting sign-ins from this address (HTTP 429)${retryAfter ? `; retry after ${retryAfter} s` : ''}`, { retryAfter, status: 429 })
}

// A refresh failure in which the server refused nothing: no answer (a
// network failure, a reset, a timeout, a lock not had in time), or one that
// says to come back (5xx, 429). Only a refusal (`invalid_grant` and the
// client's session errors that follow it, a 4xx) ends a session.
export function transientRefreshFailure(err: unknown): boolean {
  if (err instanceof HelperError) return false
  const names = ['TokenRefreshError', 'TokenRevokedError', 'TokenInvalidError', 'AuthMethodUnsatisfiableError']
  if (names.includes((err as { constructor?: { name?: string } })?.constructor?.name ?? '')) return false
  if (err instanceof OAuthResponseError) return err.status >= 500 || err.status === 429
  return true
}

const errorMessage = (err: unknown) => String((err as { message?: unknown })?.message ?? err)

// An error as `Class: message (cause)`, for a log or an answer: never a
// token (the client's errors carry none in their messages).
export function describeFailure(err: unknown): string {
  const name = (err as { constructor?: { name?: string } })?.constructor?.name ?? 'Error'
  const cause = (err as { cause?: unknown })?.cause
  const said = `${name}: ${errorMessage(err)}`
  const all = cause && errorMessage(cause) !== errorMessage(err) ? `${said} (${errorMessage(cause)})` : said
  // A server's own error text can be long: kept short in a log or a file.
  return all.length > 400 ? `${all.slice(0, 400)}…` : all
}

/** A failed fetch, kept apart from a TypeError (see `#make`). */
export class NetworkFailure extends Error {
  constructor(cause: unknown) {
    super(errorMessage(cause), { cause })
    this.name = 'NetworkFailure'
  }
}

// Both the fetch and the reading of its answer: a connection cut while the
// body is read (undici's `TypeError: terminated`, a body timeout) rejects
// in `text()`, and the client's token request lets that through as it is.
export function networkFailuresApart(fetch: typeof globalThis.fetch): typeof globalThis.fetch {
  const apart = (err: unknown) => (err instanceof TypeError ? new NetworkFailure(err) : err)
  return (async (input: RequestInfo | URL, init?: RequestInit) => {
    let res: Response
    try {
      res = await fetch(input, init)
    } catch (err) {
      throw apart(err)
    }
    if (!res.body || [101, 204, 205, 304].includes(res.status)) return res
    const reader = res.body.getReader()
    const body = new ReadableStream<Uint8Array>({
      async pull(controller) {
        try {
          const { done, value } = await reader.read()
          if (done) controller.close()
          else controller.enqueue(value)
        } catch (err) {
          controller.error(apart(err))
        }
      },
      cancel: (reason) => reader.cancel(reason),
    })
    const out = new Response(body, { status: res.status, statusText: res.statusText, headers: res.headers })
    Object.defineProperty(out, 'url', { value: res.url })
    Object.defineProperty(out, 'redirected', { value: res.redirected })
    return out
  }) as typeof globalThis.fetch
}
