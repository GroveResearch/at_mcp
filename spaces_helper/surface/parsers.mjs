// How the installed packages parse what at_mcp hands them as strings: every
// `space:` scope at_mcp asks for or checks (@atproto/oauth-scopes), and the
// space and record URI forms it writes and reads (@atproto/syntax). A
// change in either syntax shows here even when every declaration stayed the
// same (surface.mjs).
//
//   node parsers.mjs --root <dir> [--scopes-root <dir>] [--input <parsers.json>] [--out <file> | --compare <snapshot.json>]
import {createRequire} from 'node:module'
import {readFileSync, writeFileSync} from 'node:fs'
import {join, resolve} from 'node:path'
import {fileURLToPath, pathToFileURL} from 'node:url'

const args = process.argv.slice(2)
const opt = n => (args.includes(n) ? args[args.indexOf(n) + 1] : undefined)
const root = resolve(opt('--root') ?? '.')
const here = fileURLToPath(new URL('.', import.meta.url))
const input = JSON.parse(readFileSync(opt('--input') ?? join(here, 'parsers.json'), 'utf8'))
// --scopes-root: where @atproto/oauth-scopes is, when not in --root.
const scopesRoot = resolve(opt('--scopes-root') ?? root)
const load = async (name, from = root) => {
  try {
    const req = createRequire(join(from, 'package.json'))
    return await import(pathToFileURL(req.resolve(name)).href)
  } catch (err) {
    return {loadError: String(err)}
  }
}

const attempt = fn => {
  try {
    return fn()
  } catch (err) {
    return {threw: String(err).slice(0, 200)}
  }
}

const result = {scopes: {}, uris: {}}
if (input.scopes?.length) {
  const {SpacePermission, loadError} = await load('@atproto/oauth-scopes', scopesRoot)
  for (const s of input.scopes) {
    result.scopes[s] =
      typeof SpacePermission?.fromString !== 'function'
        ? {missing: loadError ?? '@atproto/oauth-scopes has no SpacePermission.fromString'}
        : attempt(() => {
            const p = SpacePermission.fromString(s)
            if (!p) return null
            const o = {}
            for (const k of ['spaceType', 'authority', 'skey', 'action', 'manage', 'collection']) o[k] = p[k] ?? null
            o.toString = String(p.toString())
            return o
          })
  }
}
if (input.uris?.length) {
  const {SpaceRef, AtUri, loadError} = await load('@atproto/syntax')
  for (const u of input.uris) {
    result.uris[u] = {
      'SpaceRef.parse': SpaceRef?.parse ? attempt(() => ({...SpaceRef.parse(u)})) : {missing: loadError ?? 'no SpaceRef.parse'},
      AtUri: AtUri ? attempt(() => new AtUri(u).toString()) : {missing: loadError ?? 'no AtUri'},
    }
  }
}

const out = JSON.stringify(result, null, 2) + '\n'
if (opt('--out')) writeFileSync(opt('--out'), out)
if (!opt('--compare')) {
  if (!opt('--out')) process.stdout.write(out)
  process.exit(0)
}
const before = JSON.parse(readFileSync(opt('--compare'), 'utf8'))
let bad = 0
let n = 0
for (const kind of ['scopes', 'uris']) {
  for (const [k, v] of Object.entries(result[kind])) {
    n++
    const a = JSON.stringify(before[kind]?.[k])
    const b = JSON.stringify(v)
    if (a !== b) {
      bad++
      console.log(`CHANGED ${kind === 'scopes' ? 'scope' : 'uri'} ${k}\n  old ${a}\n  new ${b}`)
    }
  }
}
console.log(`parsers: ${n} parsed (${Object.keys(result.scopes).length} scopes, ${Object.keys(result.uris).length} URIs); ${bad} parse differently`)
process.exit(bad ? 1 : 0)
