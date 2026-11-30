// Acting as a group: a group token from the group's host
// (`org.atgrp.internal.getGroupAuth`), bound to a DPoP key made for it alone,
// then calls as the group with it. The host is the group's PDS and
// authorization server; the caller proves who it is with a service token
// from its own PDS, and the token's scopes are what its roles in the group
// allow in `space`. This is how a founder makes the group's first spaces,
// invites people, and admits members. It follows group-host's own client
// (`atgrp`'s GroupSession): the proof names the host as it names itself
// (`/.well-known/oauth-protected-resource`'s `resource`), and a call the
// host answers with `use_dpop_nonce` is sent once more with its nonce.
import { exportJWK, generateKeyPair } from 'jose'
import { HelperError, refused, indeterminate } from './errors.ts'
import { dpopProof, type LoginKey } from './keys.ts'

export type GroupCall = { method: string; body: Record<string, unknown> }

export async function asGroup(
  fetch: typeof globalThis.fetch,
  {
    hostUrl,
    serviceToken,
    group,
    space,
    calls,
  }: { hostUrl: string; serviceToken: string; group: string; space: string; calls: GroupCall[] },
) {
  const base = hostUrl.replace(/\/+$/, '')
  // A host name DNS has no answer for is said as that, a refusal (nothing
  // reached the host), apart from any other failure to reach it.
  const reach = async (url: string, init?: RequestInit) => {
    try {
      return await fetch(url, init)
    } catch (err) {
      const code = String((err as { cause?: { code?: unknown } })?.cause?.code ?? '')
      if (code === 'ENOTFOUND') {
        throw refused('no_such_host', `${new URL(url).host} doesn't resolve: DNS has no answer for it`)
      }
      // A lookup that failed for now (EAI_AGAIN): not a name that doesn't exist.
      if (code === 'EAI_AGAIN') {
        throw refused('dns_unavailable', `${new URL(url).host}'s address couldn't be looked up just now`)
      }
      throw err
    }
  }
  const meta = await read(await reach(`${base}/.well-known/oauth-protected-resource`), 'the host\'s metadata')
  const resource = String((meta as { resource?: string }).resource ?? base).replace(/\/+$/, '')
  const pair = await generateKeyPair('ES256', { extractable: true })
  const key = { jwk: await exportJWK(pair.publicKey), privateKey: pair.privateKey } as unknown as LoginKey
  let nonce: string | undefined

  const post = async (method: string, authorization: string, token: string | undefined, body: unknown) => {
    for (let attempt = 0; ; attempt++) {
      const proof = await dpopProof(key, 'POST', `${resource}/xrpc/${method}`, { accessToken: token, nonce })
      const res = await reach(`${base}/xrpc/${method}`, {
        method: 'POST',
        headers: { authorization, dpop: proof, 'content-type': 'application/json' },
        body: JSON.stringify(body),
      })
      const given = res.headers.get('dpop-nonce')
      if (given) nonce = given
      const stale = (res.headers.get('www-authenticate') ?? '').includes('use_dpop_nonce')
      if (stale && attempt === 0) continue
      return read(res, method)
    }
  }

  const auth = (await post('org.atgrp.internal.getGroupAuth', `Bearer ${serviceToken}`, undefined, {
    group,
    space,
  })) as { accessJwt?: string }
  if (!auth.accessJwt) throw refused('GroupAuthRefused', 'the group host gave no group token')
  const token = auth.accessJwt
  const results: unknown[] = []
  // The calls go one after another: one that fails after others went
  // through says how many did (`completed`), so what was done is known.
  for (const call of calls) {
    try {
      results.push(await post(call.method, `DPoP ${token}`, token, call.body))
    } catch (err) {
      if (results.length === 0) throw err
      const e = err instanceof HelperError ? err : indeterminate('transport', `${new URL(base).host} didn't answer`)
      throw new HelperError(e.failureClass, e.code, e.message, { ...(e.details ?? {}), completed: results.length })
    }
  }
  return { results }
}

async function read(res: Response, what: string): Promise<unknown> {
  const text = await res.text()
  let body: unknown = {}
  try {
    body = text ? JSON.parse(text) : {}
  } catch {
    body = { message: text.slice(0, 300) }
  }
  if (res.ok) return body
  const { error, message } = body as { error?: string; message?: string }
  const said = `${what} answered ${res.status}${error ? ` ${error}` : ''}${message ? `: ${message}` : ''}`
  if (res.status >= 500) throw indeterminate(error ?? `Status${res.status}`, said, { status: res.status })
  throw refused(error ?? `Status${res.status}`, said, { status: res.status })
}
