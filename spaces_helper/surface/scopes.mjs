// How the installed @atproto/oauth-scopes parses the `space:` scopes at_mcp
// uses (scopes.json), so a change in the scope syntax shows as a change here
// even where every declaration stayed the same.
//
//   node scopes.mjs --root <dir> [--out <file> | --compare <snapshot.json>]
import {createRequire} from 'node:module'
import {readFileSync, writeFileSync} from 'node:fs'
import {join, resolve} from 'node:path'
import {fileURLToPath, pathToFileURL} from 'node:url'

const args = process.argv.slice(2)
const opt = n => (args.includes(n) ? args[args.indexOf(n) + 1] : undefined)
const root = resolve(opt('--root') ?? '.')
const here = fileURLToPath(new URL('.', import.meta.url))
const {scopes} = JSON.parse(readFileSync(join(here, 'scopes.json'), 'utf8'))
const req = createRequire(join(root, 'package.json'))
const {SpacePermission} = await import(pathToFileURL(req.resolve('@atproto/oauth-scopes')).href)
if (typeof SpacePermission?.fromString !== 'function') {
  console.error('scopes: this @atproto/oauth-scopes has no SpacePermission.fromString; the space: scope parser moved or is gone')
  process.exit(1)
}

const parsed = {}
for (const s of scopes) {
  let p
  try {
    p = SpacePermission.fromString(s)
  } catch (err) {
    parsed[s] = {threw: String(err)}
    continue
  }
  parsed[s] = p
    ? Object.fromEntries(
        ['spaceType', 'authority', 'skey', 'action', 'manage', 'collection']
          .map(k => [k, p[k] === undefined ? null : p[k]]),
      )
    : null
  if (p) parsed[s].toString = String(p.toString())
}
const out = JSON.stringify(parsed, null, 2) + '\n'
if (opt('--compare')) {
  const before = JSON.parse(readFileSync(opt('--compare'), 'utf8'))
  let bad = 0
  for (const s of scopes) {
    const a = JSON.stringify(before[s])
    const b = JSON.stringify(parsed[s])
    if (a !== b) {
      bad++
      console.log(`CHANGED ${s}\n  old ${a}\n  new ${b}`)
    }
  }
  console.log(`scopes: ${scopes.length} parsed; ${bad} parse differently`)
  if (opt('--out')) writeFileSync(opt('--out'), out)
  process.exit(bad ? 1 : 0)
}
if (opt('--out')) writeFileSync(opt('--out'), out)
else process.stdout.write(out)
