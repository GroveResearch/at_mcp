// Works out and writes the Spaces helper's new pins (scripts/spaces_repin.sh).
//
//   node scripts/spaces_repin_pins.mjs --package-json spaces_helper/package.json
//     (--version <v> | --tag <dist-tag> | --tarballs <dir>)
//     [--pkg <name>@<version>]... [--missing fail|keep|latest] [--write]
//
// Every dependency named @atproto/* or @atproto-labs/* is re-pinned:
//   --version   to that exact version, which each must have on the registry
//   --tag       to the version each package's dist-tag names
//   --tarballs  to the packed packages in <dir> (`file:` pins), with every
//               packed package also an npm override, so a package built from
//               the same tree never resolves a registry copy of its siblings
// --pkg overrides one package. A package the choice gives no version for
// fails the run, unless --missing says to keep its pin or take `latest`.
// Prints {old, new, overrides} as JSON; --write changes the package.json.
import {execFileSync} from 'node:child_process'
import {readFileSync, readdirSync, writeFileSync} from 'node:fs'
import {join, resolve} from 'node:path'

const args = process.argv.slice(2)
const one = n => (args.includes(n) ? args[args.indexOf(n) + 1] : undefined)
const all = n => args.flatMap((a, i) => (a === n ? [args[i + 1]] : []))
const pkgFile = one('--package-json')
const version = one('--version')
const tag = one('--tag')
const tarballs = one('--tarballs')
const missing = one('--missing') ?? 'fail'
const explicit = Object.fromEntries(
  all('--pkg').map(s => {
    const at = s.lastIndexOf('@')
    return [s.slice(0, at), s.slice(at + 1)]
  }),
)
if (!pkgFile || [version, tag, tarballs].filter(Boolean).length !== 1) {
  console.error('give --package-json and exactly one of --version, --tag, --tarballs')
  process.exit(2)
}
const ours = name => /^@atproto(-labs)?\//.test(name)

const npmView = (spec, field) => {
  try {
    const out = execFileSync('npm', ['view', spec, field, '--json'], {
      encoding: 'utf8',
      stdio: ['ignore', 'pipe', 'ignore'],
    }).trim()
    if (!out) return undefined
    const v = JSON.parse(out)
    return Array.isArray(v) ? v[v.length - 1] : v
  } catch {
    return undefined
  }
}

const packed = {}
if (tarballs) {
  const dir = resolve(tarballs)
  for (const f of readdirSync(dir).filter(f => f.endsWith('.tgz')).sort()) {
    const meta = JSON.parse(
      execFileSync('tar', ['-xzOf', join(dir, f), 'package/package.json'], {encoding: 'utf8'}),
    )
    packed[meta.name] = {spec: `file:${join(dir, f)}`, version: meta.version}
  }
}

const pkg = JSON.parse(readFileSync(pkgFile, 'utf8'))
const old = {}
const next = {}
const problems = []
for (const field of ['dependencies', 'devDependencies']) {
  for (const [name, spec] of Object.entries(pkg[field] ?? {})) {
    if (!ours(name)) continue
    old[name] = spec
    let want = explicit[name]
    if (!want && version) want = npmView(`${name}@${version}`, 'version')
    if (!want && tag) want = npmView(`${name}@${tag}`, 'version')
    if (!want && tarballs) want = packed[name]?.spec
    if (!want) {
      if (missing === 'keep') want = spec
      else if (missing === 'latest') want = npmView(`${name}@latest`, 'version')
    }
    if (!want) {
      problems.push(`${name}: no version for ${version ?? tag ?? tarballs}`)
      continue
    }
    next[name] = want
    if (pkg[field][name] !== want) pkg[field][name] = want
  }
}

const overrides = {}
if (tarballs) for (const [name, {spec}] of Object.entries(packed)) overrides[name] = spec
if (problems.length) {
  console.error(problems.join('\n'))
  console.error('(--missing keep or --missing latest to go on without them)')
  process.exit(1)
}
if (args.includes('--write')) {
  if (tarballs) pkg.overrides = {...(pkg.overrides ?? {}), ...overrides}
  writeFileSync(pkgFile, JSON.stringify(pkg, null, 2) + '\n')
}
console.log(JSON.stringify({old, new: next, overrides}, null, 2))
