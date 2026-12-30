// at_mcp-spaces: at_mcp's helper for OAuth sessions and Spaces.
//
// It speaks JSON-RPC 2.0 on stdio, one JSON object per line, to the one
// at_mcp process that started it, and stops when its input ends. The first
// call is `init`, with the configuration; every other call names an account
// by DID. Log lines go out as `log` notifications on stdout, so nothing else
// shares the channel.
import { createInterface } from 'node:readline'
import { HelperError } from './errors.ts'
import { generateKey, keyProof, loadKey, publicKey } from './keys.ts'
import type { Log } from './log.ts'
import { OAuthSessions } from './oauth.ts'
import { Spaces } from './spaces.ts'
import { asGroup } from './group.ts'
import { readOnlySpaces } from './scopes.ts'
import { verifiedRecord } from './records.ts'
import { signTos } from './terms.ts'
import { logged } from './requestlog.ts'
import { classify } from './classify.ts'
import { guardedFetch } from './guard.ts'
import { hold } from './within.ts'
import { NoticeHeard, noticed, type Notice } from './notices.ts'
import { HEADER, mark, toolCall, within } from './toolheader.ts'

export const PROTOCOL = 1
export const HELPER_VERSION = '0.1.0'

type Init = {
  stateDir: string
  userAgent: string
  plcDirectoryUrl?: string
  handleResolver?: string
  allowHttp?: boolean
  /** Origins the operator configured (its group host, its PLC directory). */
  trustedOrigins?: string[]
  inboxReaders?: string[]
  tosHash?: string
  signInBudget?: { max?: number; windowMs?: number; dayMax?: number }
  /** A file each request is logged to, one JSON line each (requestlog.ts). */
  requestLog?: string
  /** The headers a server's notice comes in, named by at_mcp (notices.ts). */
  noticeHeaders?: string[]
}

type Handler = (params: Record<string, any>) => Promise<unknown>

export class Helper {
  oauth?: OAuthSessions
  spaces?: Spaces
  fetch?: typeof globalThis.fetch
  // The guarded fetch (guard.ts): for every host a DID document names.
  guarded?: typeof globalThis.fetch
  allowHttp = false
  constructor(
    readonly log: Log,
    readonly baseFetch: typeof globalThis.fetch = globalThis.fetch,
  ) {}

  init(config: Init) {
    const ua = config.userAgent
    // Every request the helper makes names at_mcp, so a service's logs show
    // at_mcp use exactly.
    const fetch = (input: RequestInfo | URL, init?: RequestInit, hops = 0): Promise<Response> => {
      const req = new Request(input as RequestInfo, init)
      const signal = init?.signal ?? (input instanceof Request ? input.signal : undefined)
      if (!req.headers.has('user-agent') || !req.headers.get('user-agent')!.startsWith('at_mcp/')) {
        req.headers.set('user-agent', ua)
      }
      // The redirect mode, and the dispatcher a guarded fetch connects
      // through (guard.ts), go on with the request.
      const pass: Record<string, unknown> = {}
      if (init?.redirect) pass.redirect = init.redirect
      const dispatcher = (init as { dispatcher?: unknown } | undefined)?.dispatcher
      if (dispatcher) pass.dispatcher = dispatcher
      // The caller's own signal goes on too: `req.signal` only follows it, by
      // a weak reference, so its time limit could be lost with `req`.
      if (signal) pass.signal = signal
      const letGo = input instanceof Request ? hold(input) : undefined
      // During a tool call, its name to Delvetown's own services alone
      // (toolheader.ts); never on a request the guard pinned to an address
      // it checked, which goes to a host someone else named.
      if (dispatcher) req.headers.delete(HEADER)
      else mark(req)
      // fetch would follow a redirect with every header it was given, the
      // tool's to whatever host the answer names: a request carrying it
      // follows its redirects here, each hop decided again.
      const follow = req.headers.has(HEADER) && req.redirect === 'follow'
      // A copy to send on: a body is kept until the answer says whether a
      // redirect needs it again.
      const again = follow ? req.clone() : undefined
      if (follow) pass.redirect = 'manual'
      const sent = noticed(
        req.url,
        this.baseFetch(req, Object.keys(pass).length ? (pass as RequestInit) : undefined),
        config.noticeHeaders ?? [],
      )
      if (letGo) sent.catch(letGo)
      const answer = config.requestLog ? logged(config.requestLog, req, sent) : sent
      // (A guarded fetch's requests are never followed: it sends them manual.)
      return again ? answer.then((res) => redirected(res, again, hops, (next) => fetch(next, signal ? { signal } : undefined, hops + 1))) : answer
    }
    this.fetch = fetch
    this.allowHttp = !!config.allowHttp
    this.oauth = new OAuthSessions({
      stateDir: config.stateDir,
      fetch,
      log: this.log,
      plcDirectoryUrl: config.plcDirectoryUrl,
      handleResolver: config.handleResolver,
      allowHttp: config.allowHttp,
      tosHash: config.tosHash,
      signInBudget: config.signInBudget,
    })
    // A sign-in begun for another process and never finished goes once its
    // 10 minutes are up, even if no begin or finish comes after.
    void this.oauth.dropExpiredPersisted().catch(() => {})
    const trusted = new Set((config.trustedOrigins ?? []).map((o) => new URL(o).origin))
    // Spaces, and record.verify, reach the hosts DID documents name (a
    // group's host, a principal's PDS), so every request they make is
    // guarded (guard.ts). The operator's own hosts are trusted by name: its
    // group host and PLC directory, and the PDS of each account signed in
    // here (#473).
    this.guarded = guardedFetch(fetch, {
      allowPrivate: !!config.allowHttp,
      trusted: async (origin) => trusted.has(origin) || (await this.oauth!.isOwnService(origin)),
      fakeDnsProbe: config.plcDirectoryUrl ? new URL(config.plcDirectoryUrl).hostname : undefined,
    })
    this.spaces = new Spaces(
      {
        stateDir: config.stateDir,
        fetch: this.guarded,
        plcDirectoryUrl: config.plcDirectoryUrl,
        inboxReaders: config.inboxReaders ?? [],
      },
      this.oauth,
    )
    // A space client is bound to the session it was opened with, DPoP key
    // and all, so a new login drops the account's open spaces.
    this.oauth.onNewSession = (did) => this.spaces?.forget(did)
    return { protocol: PROTOCOL, version: HELPER_VERSION }
  }

  get #o() {
    if (!this.oauth) throw new HelperError('refused', 'not_initialized', 'call init first')
    return this.oauth
  }
  get #s() {
    if (!this.spaces) throw new HelperError('refused', 'not_initialized', 'call init first')
    return this.spaces
  }

  methods: Record<string, Handler> = {
    init: async (p) => this.init(p as Init),
    'key.generate': async (p) => strip(await generateKey(p.keyFile)),
    // Calls as a group (its host's group token): a founder's first space,
    // an invite, an admission.
    'group.act': async (p) => {
      if (!this.fetch) throw new Error('not initialized')
      return asGroup(this.fetch, p as never)
    },
    'key.public': async (p) => strip(await publicKey(p.keyFile)),
    'key.prove': async (p) => ({
      proof: await keyProof(await loadKey(p.keyFile), {
        iss: p.iss,
        sub: p.sub,
        aud: p.aud,
        lxm: p.lxm,
        ...(typeof p.principal === 'string' ? { principal: p.principal } : {}),
        ...(typeof p.codeHash === 'string' ? { codeHash: p.codeHash } : {}),
      }),
    }),
    // The agent's consent to its PDS's terms at signup: the key signs the
    // exact bytes the PDS serves at /tos (Welcome Mat).
    'key.signTos': async (p) => signTos(this.fetch!, String(p.keyFile), String(p.origin), { allowHttp: this.allowHttp }),
    'oauth.login': async (p) => this.#o.login({ account: p.account, keyFile: p.keyFile, scope: p.scope, priority: !!p.priority }),
    'oauth.loginOnce': async (p) => this.#o.loginOnce({ account: p.account, keyFile: p.keyFile, scope: p.scope, priority: !!p.priority, bindLoginKey: !!p.bindLoginKey }),
    'oauth.serviceAuthOnce': async (p) => this.#o.serviceAuthOnce({ handle: String(p.handle), aud: String(p.aud), lxm: String(p.lxm) }),
    'oauth.deleteSelfOnce': async (p) => this.#o.deleteSelfOnce(String(p.handle)),
    'oauth.endOnce': async (p) => this.#o.endOnce(p.handle),
    // A sign-in a person approves in a browser, for an account with no
    // login key here: the link, then the address the browser ended on.
    // persist: kept for another process to finish (at_mcp-accounts login
    // --begin, then --finish).
    'oauth.begin': async (p) =>
      this.#o.begin({ account: String(p.account), did: String(p.did), scope: String(p.scope), persist: p.persist === true }),
    'oauth.finish': async (p) => this.#o.finish({ url: String(p.url) }),
    // Another app's grant (the town AppView's read on the inbox), approved
    // with the account's key.
    'oauth.approveFor': async (p) => this.#o.approveFor(p as never),
    // An outside app's sign-in as the account: what it asks, then approving it.
    // The PDS a principal's DID document names: anyone's address, so guarded.
    'record.verify': async (p) => {
      // Never unguarded: before init there is no guard, so nothing is sent.
      if (!this.guarded) throw new Error('not initialized')
      return verifiedRecord(p as never, this.allowHttp, this.guarded)
    },
    'scope.readOnlySpaces': async (p) =>
      readOnlySpaces(String(p.scope ?? ''), (p.types as string[]) ?? [], p.authority as string | undefined),
    'oauth.previewApp': async (p) => this.#o.previewApp(p as never),
    'oauth.approveApp': async (p) => this.#o.approveApp(p as never),
    'oauth.credentials': async (p) =>
      this.#o.credentials(p.did, { refresh: !!p.refresh, relogin: p.relogin }),
    'oauth.status': async (p) => this.#o.status(p.did),
    'oauth.logout': async (p) => {
      this.#s.forget(p.did)
      return this.#o.logout(p.did)
    },
    'space.create': async (p) => this.#s.create(p.did, p as never),
    'space.list': async (p) => this.#s.list(p.did, p),
    'space.get': async (p) => this.#s.getSpace(p.did, p.space),
    'space.authorize': async (p) => this.#s.authorize(p.did, p.space),
    'space.records.create': async (p) => this.#s.createRecord(p.did, p.space, p.collection, p.record, p.rkey),
    'space.records.put': async (p) => this.#s.putRecord(p.did, p.space, p.collection, p.rkey, p.record),
    'space.records.get': async (p) => this.#s.getRecord(p.did, p.space, p.collection, p.rkey, p.repo),
    'space.records.list': async (p) => this.#s.listRecords(p.did, p.space, p),
    'space.records.delete': async (p) => this.#s.deleteRecord(p.did, p.space, p.collection, p.rkey),
    'space.records.clear': async (p) => this.#s.clearRecords(p.did, p.space),
    'space.writers': async (p) => this.#s.writers(p.did, p.space, p),
    'space.all': async (p) => this.#s.all(p.did, p.space, p),
    'space.members.put': async (p) => this.#s.members(p.did, p.space, 'put', p.members),
    'space.members.remove': async (p) => this.#s.members(p.did, p.space, 'remove', p.members),
    'space.members.list': async (p) => this.#s.members(p.did, p.space, 'list'),
    'space.pull': async (p) => this.#s.pull(p.did, p.space, p.repo),
    'inbox.ensure': async (p) => this.#s.ensureInbox(p.did, p.addReaders === true, p.vetoed === true),
    'space.delegationToken': async (p) => this.#s.delegationToken(p.did, p.space),
  }

  async handle(line: string): Promise<string | null> {
    let msg: { id?: unknown; method?: string; params?: Record<string, unknown> }
    try {
      msg = JSON.parse(line)
    } catch {
      return JSON.stringify({ jsonrpc: '2.0', id: null, error: { code: -32700, message: 'parse error' } })
    }
    const { id = null, method = '', params = {} } = msg
    const handler = this.methods[method]
    if (!handler) {
      return JSON.stringify({ jsonrpc: '2.0', id, error: { code: -32601, message: `unknown method ${method}` } })
    }
    // The notices this call's requests get go back with its answer
    // (notices.ts), whichever way it ends.
    const notices: Notice[] = []
    const withNotices = (answer: Record<string, unknown>) =>
      JSON.stringify(notices.length ? { ...answer, notices } : answer)
    try {
      // A call at_mcp makes during a tool call names it (toolheader.ts);
      // the handler never sees it.
      // Sign-in and keys are never part of a tool call.
      const { atMcpTool: _, ...rest } = params as Record<string, unknown>
      const signIn = method.startsWith('oauth.') || method.startsWith('key.')
      const result = await NoticeHeard.run(notices, () => within(signIn ? undefined : toolCall(params), () => handler(rest)))
      return withNotices({ jsonrpc: '2.0', id, result: result ?? null })
    } catch (err) {
      return withNotices({ jsonrpc: '2.0', id, error: classify(err) })
    }
  }
}

// A redirect answered to a request sent with `redirect: 'manual'` in place
// of fetch's own following: followed as fetch would (at most 20 hops; 303,
// and 301 or 302 to a POST, become a GET without its body; credentials
// dropped for another origin), through `send`, which decides the tool's
// header for the new address. Anything else is the answer.
const MAX_HOPS = 20
async function redirected(
  res: Response,
  req: Request,
  hops: number,
  send: (next: Request) => Promise<Response>,
): Promise<Response> {
  const location = res.headers.get('location')
  if (![301, 302, 303, 307, 308].includes(res.status) || location === null) return res
  if (hops >= MAX_HOPS) throw new TypeError('fetch failed', { cause: new Error('redirect count exceeded') })
  const to = new URL(location, req.url)
  if (to.protocol !== 'http:' && to.protocol !== 'https:') throw new TypeError('fetch failed', { cause: new Error('redirect to a non-http address') })
  await res.body?.cancel()
  const get = (res.status === 303 && req.method !== 'HEAD') || ([301, 302].includes(res.status) && req.method === 'POST')
  const headers = new Headers(req.headers)
  headers.delete(HEADER)
  if (to.origin !== new URL(req.url).origin) for (const h of ['authorization', 'cookie', 'proxy-authorization']) headers.delete(h)
  if (get) for (const h of ['content-type', 'content-length', 'content-encoding', 'content-language', 'content-location']) headers.delete(h)
  const init: RequestInit & { duplex?: string } = { method: get ? 'GET' : req.method, headers, redirect: 'follow', signal: req.signal }
  if (!get && req.body) {
    init.body = req.body
    init.duplex = 'half'
  }
  return send(new Request(to, init))
}

const strip = ({ didKey, jkt }: { didKey: string; jkt: string }) => ({ didKey, jkt })

export { classify }

export function run() {
  const write = (s: string) => process.stdout.write(s + '\n')
  const log: Log = (level, message, meta) =>
    write(JSON.stringify({ jsonrpc: '2.0', method: 'log', params: { level, message, ...(meta ?? {}) } }))
  const helper = new Helper(log)
  const rl = createInterface({ input: process.stdin, crlfDelay: Infinity })
  let pending = 0
  let closed = false
  rl.on('line', (line) => {
    if (!line.trim()) return
    pending++
    helper
      .handle(line)
      .then((out) => out && write(out))
      .finally(() => {
        pending--
        if (closed && pending === 0) process.exit(0)
      })
  })
  rl.on('close', () => {
    closed = true
    if (pending === 0) process.exit(0)
  })
}
