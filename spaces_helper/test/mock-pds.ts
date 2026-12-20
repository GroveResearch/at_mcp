// A stand-in for the town PDS's authorization server with the signed
// authorize path (Welcome Mat's agent-authorization extension), and a PLC directory and
// handle resolver for one account. Enough of atproto OAuth for a stock
// oauth-client to complete a login: metadata, PAR, authorize (preview and
// signed consent), token and refresh. It checks what the real path will
// check: the wm+jwt's signature and `cnf.jkt`, the proof's `htu`, `ath` and
// nonce, single use of the proof's `jti` and of the `request_uri`, and that
// `login_hint` names the account whose key signed.
import { createServer, type IncomingMessage, type Server } from 'node:http'
import { createHash, randomBytes } from 'node:crypto'
import { calculateJwkThumbprint, decodeProtectedHeader, importJWK, jwtVerify, type JWK } from 'jose'

export type MockPds = {
  url: string
  did: string
  handle: string
  enroll(jkt: string): void
  revokeKey(): void
  /** Pauses the agent, as the PDS does while its principal's account is deactivated: nothing revoked. */
  pause(paused: boolean): void
  /** Holds the account as a join waiting for its principal's endorsement (AccountPendingApproval). */
  pend(pending: boolean): void
  /** A stop's description, as the PDS refuses a stopped account's key (AgentStopped), or null; and the HTTP status it answers with (401 by default). */
  stop(description: string | null, status?: number): void
  /** The HTTP status a signed authorize with a key that isn't enrolled is refused with (invalid_token; 401 by default). */
  keyRefusalStatus?: number
  switchOff(off: boolean): void
  previews: number
  consents: number
  tokensIssued: number
  refreshes: number
  pars: number
  noExtension?: boolean
  /** Answer this many authorize fetches 429, as the PDS's per-address limit does. */
  limitAuthorize?: number
  /** Answer this many pushed authorization requests 429. */
  limitPar?: number
  /** Signed authorizes received (each counts against the address, as the PDS's limit counts them). */
  signedAuthorizes: number
  /** Pushed authorization requests received. */
  /** Answer every signed authorize past this many 429, as the PDS's per-address window does; and how many it did. */
  signedLimit?: number
  signedLimited: number
  /** The headers a signedLimit 429 carries (default: retry-after 300). */
  signedLimitHeaders?: Record<string, string>
  previewOverride?: (preview: Record<string, unknown>) => Record<string, unknown>
  /** Refuse every new sign-in at PAR, as a PDS that can't resolve a permission's lexicon does. */
  refuseLogins?: boolean
  /** Answer every new sign-in 503 at PAR, as a PDS that is down for a moment does. */
  loginsDown?: boolean
  /** Refresh tokens revoked by the client they were issued to. */
  revoked: number
  accessTokenTtl: number
  /** Answer a revoke 503, as a server that is down does. */
  refuseRevoke?: boolean
  /** Answer a refresh 503, as a token endpoint that is down does. */
  refuseRefresh?: boolean
  /** Grant the scope expanded (a permission set spelled out), as a real PDS answers it: other text than asked for. */
  expandScope?: boolean
  /** Revokes asked by another client than the token's: answered 200, as RFC 7009 has it, and nothing revoked. */
  revokesRefused: number
  /** Refresh tokens still live. */
  liveRefreshTokens(): number
  userAgents: string[]
  lastAccessToken?: string
  /** The thumbprint of the DPoP key the last code exchange was bound to (the token's `jkt`). */
  lastTokenJkt?: string
  /** Service auth minted (`getServiceAuth`): its lxm and the DPoP key's thumbprint. */
  serviceAuths: { lxm: string | null; aud: string | null; jkt?: string }[]
  /** Refuse getServiceAuth with this status and message, as the PDS refuses a session it doesn't mint for. */
  refuseServiceAuth?: { status: number; message: string }
  /** deleteSelf calls: the body and the DPoP key's thumbprint. */
  deleteSelfs: { body: unknown; jkt?: string }[]
  /** Answer deleteSelf with this status and XRPC error instead of `{}`. */
  refuseDeleteSelf?: { status: number; error: string; message: string }
  close(): Promise<void>
}

const read = (req: IncomingMessage) =>
  new Promise<string>((resolve) => {
    let s = ''
    req.on('data', (c) => (s += c))
    req.on('end', () => resolve(s))
  })

export async function startMockPds(): Promise<MockPds> {
  const did = 'did:plc:agenttestaaaaaaaaaaaaaaa'
  const handle = 'agent.test'
  // A second account on the same PDS, which a person may choose in the
  // browser instead of the one asked for.
  const otherDid = 'did:plc:otheraccountaaaaaaaaaaaa'
  let enrolled: string | null = null
  let paused = false
  let joinPending = false
  let stopped: string | null = null
  let stoppedStatus = 401
  let switchedOff = false
  const requests = new Map<string, { params: URLSearchParams; used: boolean }>()
  const codes = new Map<string, { scope: string; clientId: string; redirect: string; challenge: string; sub?: string }>()
  // Each refresh token with the scope and the client it was issued to, and
  // each access token with its refresh token, as the PDS keeps token rows.
  const refreshTokens = new Map<string, { scope: string; clientId: string }>()
  const accessTokens = new Map<string, string>()
  const usedJti = new Set<string>()
  let nonce = randomBytes(8).toString('hex')

  const state = {} as MockPds
  let origin = ''

  const server: Server = createServer(async (req, res) => {
    const url = new URL(req.url!, origin)
    state.userAgents.push(String(req.headers['user-agent'] ?? ''))
    if (process.env.MOCK_DEBUG) console.error('MOCK', req.method, req.url)
    const send = (status: number, body: unknown, headers: Record<string, string> = {}) => {
      res.writeHead(status, { 'content-type': 'application/json', 'dpop-nonce': nonce, ...headers })
      res.end(JSON.stringify(body))
    }
    try {
      if (decodeURIComponent(url.pathname) === `/${did}`) return send(200, didDoc())
      if (decodeURIComponent(url.pathname) === `/${otherDid}`) return send(200, didDoc(otherDid, 'other.test'))
      if (url.pathname === '/xrpc/com.atproto.identity.resolveHandle') {
        return url.searchParams.get('handle') === handle ? send(200, { did }) : send(400, { error: 'InvalidRequest' })
      }
      if (url.pathname === '/.well-known/oauth-protected-resource') {
        return send(200, { resource: origin, authorization_servers: [origin], scopes_supported: [], bearer_methods_supported: ['header'] })
      }
      if (url.pathname === '/.well-known/oauth-authorization-server') return send(200, asMetadata())
      if (url.pathname === '/oauth/par' && req.method === 'POST') {
        state.pars++
        if (state.limitPar) {
          state.limitPar--
          return send(429, { error: 'rate_limit_exceeded', error_description: 'Too many requests, please try again later' }, { 'retry-after': '42' })
        }
        if (switchedOff) return send(401, { error: 'AgentAuthorizationOff', error_description: 'Agent authorization is off on this server: agent sessions are suspended' })
        if (state.refuseLogins) return send(400, { error: 'invalid_request', error_description: 'Unable to resolve Lexicon schema town.delve.agent.inbox\n\u0007' + 'x'.repeat(600) })
        if (state.loginsDown) return send(503, { error: 'temporarily_unavailable' })
        const params = new URLSearchParams(await read(req))
        const requestUri = `urn:ietf:params:oauth:request_uri:req-${randomBytes(8).toString('hex')}`
        requests.set(requestUri, { params, used: false })
        return send(201, { request_uri: requestUri, expires_in: 300 })
      }
      if (url.pathname === '/oauth/authorize' && req.method === 'GET') return authorize(req, url, send, res)
      if (url.pathname === '/oauth/token' && req.method === 'POST') {
        const params = new URLSearchParams(await read(req))
        if (params.get('grant_type') === 'authorization_code') {
          const code = codes.get(params.get('code') ?? '')
          if (!code) return send(400, { error: 'invalid_grant' })
          codes.delete(params.get('code')!)
          const challenge = createHash('sha256').update(params.get('code_verifier') ?? '').digest('base64url')
          if (challenge !== code.challenge) return send(400, { error: 'invalid_grant', error_description: 'pkce' })
          const { jwk } = decodeProtectedHeader(String(req.headers.dpop ?? ''))
          state.lastTokenJkt = jwk ? await calculateJwkThumbprint(jwk, 'sha256') : undefined
          return send(200, tokens(code.scope, code.clientId, code.sub))
        }
        if (params.get('grant_type') === 'refresh_token') {
          if (switchedOff) return send(401, { error: 'AgentAuthorizationOff', error_description: 'Agent authorization is off on this server: agent sessions are suspended' })
          if (state.refuseRefresh) return send(503, { error: 'temporarily_unavailable' })
          const row = refreshTokens.get(params.get('refresh_token') ?? '')
          if (!row || !enrolled) return send(400, { error: 'invalid_grant' })
          // Only the client it was issued to may use it.
          if (row.clientId !== params.get('client_id')) return send(400, { error: 'invalid_grant', error_description: 'Token was not issued to this client' })
          drop(params.get('refresh_token')!)
          state.refreshes++
          return send(200, tokens(row.scope, row.clientId))
        }
        return send(400, { error: 'unsupported_grant_type' })
      }
      if (url.pathname === '/xrpc/com.atproto.server.getServiceAuth') {
        const token = String(req.headers.authorization ?? '').replace(/^DPoP /, '')
        if (!accessTokens.has(token)) return send(401, { error: 'InvalidToken', message: 'unknown token' })
        const { jwk } = decodeProtectedHeader(String(req.headers.dpop ?? ''))
        const jkt = jwk ? await calculateJwkThumbprint(jwk, 'sha256') : undefined
        state.serviceAuths.push({ lxm: url.searchParams.get('lxm'), aud: url.searchParams.get('aud'), jkt })
        if (state.refuseServiceAuth) return send(state.refuseServiceAuth.status, { error: 'InvalidRequest', message: state.refuseServiceAuth.message })
        return send(200, { token: `svc.${randomBytes(6).toString('hex')}.sig` })
      }
      if (url.pathname === '/xrpc/town.delve.agent.deleteSelf') {
        const token = String(req.headers.authorization ?? '').replace(/^DPoP /, '')
        if (!accessTokens.has(token)) return send(401, { error: 'InvalidToken', message: 'unknown token' })
        const { jwk } = decodeProtectedHeader(String(req.headers.dpop ?? ''))
        const jkt = jwk ? await calculateJwkThumbprint(jwk, 'sha256') : undefined
        state.deleteSelfs.push({ body: JSON.parse((await read(req)) || 'null'), jkt })
        if (state.refuseDeleteSelf) return send(state.refuseDeleteSelf.status, { error: state.refuseDeleteSelf.error, message: state.refuseDeleteSelf.message })
        return send(200, {})
      }
      if (url.pathname === '/oauth/revoke') {
        if (state.refuseRevoke) return send(503, { error: 'temporarily_unavailable' })
        // As the PDS: a token issued to another client is not revoked, and
        // the answer is 200 all the same (RFC 7009).
        const params = new URLSearchParams(await read(req))
        const token = params.get('token') ?? ''
        const refresh = refreshTokens.has(token) ? token : accessTokens.get(token)
        const row = refresh ? refreshTokens.get(refresh) : undefined
        if (row && row.clientId !== params.get('client_id')) state.revokesRefused++
        else if (refresh) {
          if (refreshTokens.has(refresh)) state.revoked++
          drop(refresh)
        }
        return send(200, {})
      }
      send(404, { error: 'NotFound' })
    } catch (err) {
      // A fixed body: the error itself goes to this test's own log only.
      if (process.env.MOCK_DEBUG) console.error('MOCK error', err)
      send(500, { error: 'InternalServerError', message: 'the mock failed' })
    }
  })

  function drop(refresh: string) {
    refreshTokens.delete(refresh)
    for (const [access, r] of accessTokens) if (r === refresh) accessTokens.delete(access)
  }

  function tokens(asked: string, clientId: string, sub: string = did) {
    const access = `at-${randomBytes(12).toString('hex')}`
    const refresh = `rt-${randomBytes(12).toString('hex')}`
    // The granted scope, spelled out where the test asks: other text than
    // the scope the client's id was made from.
    const scope = state.expandScope && !asked.includes('rpc?lxm=mock') ? `${asked} rpc?lxm=mock.expanded&aud=*` : asked
    refreshTokens.set(refresh, { scope, clientId })
    accessTokens.set(access, refresh)
    state.tokensIssued++
    state.lastAccessToken = access
    return { access_token: access, token_type: 'DPoP', refresh_token: refresh, expires_in: state.accessTokenTtl, scope, sub }
  }

  async function authorize(
    req: IncomingMessage,
    url: URL,
    send: (s: number, b: unknown, h?: Record<string, string>) => void,
    res: import('node:http').ServerResponse,
  ) {
    const requestUri = url.searchParams.get('request_uri') ?? ''
    const pending = requests.get(requestUri)
    if (!pending || pending.used) return send(400, { error: 'invalid_request', error_description: 'unknown or used request_uri' })
    const p = pending.params
    if (state.limitAuthorize) {
      state.limitAuthorize--
      return send(429, { error: 'RateLimitExceeded' }, { 'retry-after': '42' })
    }
    const auth = String(req.headers.authorization ?? '')
    // A person approving in their browser, signed in at their PDS: no key.
    if (['1', 'other'].includes(url.searchParams.get('as_person') ?? '')) return consent(p, pending, url, res)
    if (!auth) {
      const accept = String(req.headers.accept ?? '')
      if (state.noExtension || !accept.includes('application/json')) {
        res.writeHead(200, { 'content-type': 'text/html' })
        return res.end('<html>login page</html>')
      }
      state.previews++
      let preview: Record<string, unknown> = {
        client_id: p.get('client_id'),
        client_metadata: { client_name: 'at_mcp' },
        scope: p.get('scope'),
        redirect_uri: p.get('redirect_uri'),
        login_hint: p.get('login_hint'),
      }
      if (state.previewOverride) preview = state.previewOverride(preview)
      return send(200, { consent_request: preview, how_to_consent: 'sign it' })
    }
    if (!auth.startsWith('DPoP ')) return send(401, { error: 'invalid_token' })
    state.signedAuthorizes++
    if (state.signedLimit != null && state.signedAuthorizes > state.signedLimit) {
      state.signedLimited++
      return send(429, { error: 'rate_limit_exceeded' }, state.signedLimitHeaders ?? { 'retry-after': '300' })
    }
    const wm = auth.slice(5)
    const proof = String(req.headers.dpop ?? '')
    const header = decodeProtectedHeader(proof)
    const jwk = header.jwk as JWK
    const key = await importJWK(jwk, 'ES256')
    const { payload: pp } = await jwtVerify(proof, key, { typ: 'dpop+jwt' })
    if (pp.htu !== `${origin}/oauth/authorize` || pp.htm !== 'GET') return send(401, { error: 'invalid_dpop_proof' })
    if (pp.nonce !== nonce) return send(401, { error: 'use_dpop_nonce' })
    if (usedJti.has(String(pp.jti))) return send(401, { error: 'invalid_dpop_proof', error_description: 'replayed' })
    usedJti.add(String(pp.jti))
    if (pp.ath !== createHash('sha256').update(wm).digest('base64url')) return send(401, { error: 'invalid_dpop_proof' })
    const { payload: wp } = await jwtVerify(wm, key, { typ: 'wm+jwt', audience: origin })
    const jkt = await calculateJwkThumbprint(jwk, 'sha256')
    if ((wp.cnf as { jkt?: string })?.jkt !== jkt) return send(401, { error: 'invalid_token' })
    if (joinPending) return send(401, { error: 'AccountPendingApproval', error_description: 'This account is waiting for its principal to approve it' })
    if (paused) return send(401, { error: 'AgentPaused', error_description: "This agent is paused: its principal's account is deactivated" })
    if (stopped) return send(stoppedStatus, { error: 'AgentStopped', error_description: stopped })
    if (jkt !== enrolled) return send(state.keyRefusalStatus ?? 401, { error: 'invalid_token', error_description: 'Unknown or revoked agent login key' })
    const hint = p.get('login_hint')
    if (hint && hint !== handle && hint !== did) return send(403, { error: 'access_denied' })
    return consent(p, pending, url, res)
  }

  function consent(
    p: URLSearchParams,
    pending: { used?: boolean },
    url: URL,
    res: import('node:http').ServerResponse,
  ) {
    pending.used = true
    state.consents++
    const redirect = new URL(p.get('redirect_uri')!)
    if (url.searchParams.get('deny') === '1') {
      redirect.searchParams.set('error', 'access_denied')
    } else {
      const code = `cod-${randomBytes(8).toString('hex')}`
      codes.set(code, {
        scope: p.get('scope')!,
        clientId: p.get('client_id')!,
        redirect: p.get('redirect_uri')!,
        challenge: p.get('code_challenge')!,
        sub: url.searchParams.get('as_person') === 'other' ? otherDid : did,
      })
      redirect.searchParams.set('code', code)
    }
    if (p.get('state')) redirect.searchParams.set('state', p.get('state')!)
    redirect.searchParams.set('iss', origin)
    nonce = randomBytes(8).toString('hex')
    res.writeHead(303, { location: redirect.toString(), 'dpop-nonce': nonce })
    res.end()
  }

  function didDoc(id: string = did, alias: string = handle) {
    return {
      '@context': ['https://www.w3.org/ns/did/v1'],
      id,
      alsoKnownAs: [`at://${alias}`],
      verificationMethod: [],
      service: [{ id: '#atproto_pds', type: 'AtprotoPersonalDataServer', serviceEndpoint: origin }],
    }
  }

  function asMetadata() {
    return {
      issuer: origin,
      authorization_endpoint: `${origin}/oauth/authorize`,
      token_endpoint: `${origin}/oauth/token`,
      pushed_authorization_request_endpoint: `${origin}/oauth/par`,
      revocation_endpoint: `${origin}/oauth/revoke`,
      require_pushed_authorization_requests: true,
      response_types_supported: ['code'],
      grant_types_supported: ['authorization_code', 'refresh_token'],
      code_challenge_methods_supported: ['S256'],
      token_endpoint_auth_methods_supported: ['none', 'private_key_jwt'],
      token_endpoint_auth_signing_alg_values_supported: ['ES256'],
      // ES256K first, as the reference PDS lists it.
      dpop_signing_alg_values_supported: ['ES256K', 'ES256'],
      scopes_supported: ['atproto'],
      authorization_response_iss_parameter_supported: true,
      client_id_metadata_document_supported: true,
      protected_resources: [origin],
      require_request_uri_registration: true,
      request_parameter_supported: false,
      request_uri_parameter_supported: true,
      response_modes_supported: ['query', 'fragment', 'form_post'],
      subject_types_supported: ['public'],
      prompt_values_supported: ['none', 'login', 'consent', 'select_account', 'create'],
    }
  }

  await new Promise<void>((resolve) => server.listen(0, '127.0.0.1', resolve))
  const port = (server.address() as { port: number }).port
  origin = `http://127.0.0.1:${port}`
  Object.assign(state, {
    url: origin,
    serviceAuths: [],
    deleteSelfs: [],
    did,
    handle,
    enroll: (jkt: string) => (enrolled = jkt),
    pause: (p: boolean) => void (paused = p),
    pend: (p: boolean) => void (joinPending = p),
    stop: (d: string | null, status = 401) => {
      stopped = d
      stoppedStatus = status
    },
    switchOff: (o: boolean) => void (switchedOff = o),
    revokeKey: () => {
      enrolled = null
      refreshTokens.clear()
      accessTokens.clear()
    },
    revokesRefused: 0,
    revoked: 0,
    liveRefreshTokens: () => refreshTokens.size,
    previews: 0,
    signedAuthorizes: 0,
    pars: 0,
    signedLimited: 0,
    consents: 0,
    tokensIssued: 0,
    refreshes: 0,
    accessTokenTtl: 3600,
    userAgents: [],
    close: () => new Promise<void>((r) => server.close(() => r())),
  })
  return state
}
