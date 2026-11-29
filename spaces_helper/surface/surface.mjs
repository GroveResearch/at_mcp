// The public API of Bluesky's Spaces packages that this code depends on, read
// from the installed packages' type declarations, so a re-pin can tell
// exactly what changed in the parts it uses.
//
//   node surface.mjs --root <dir> --entries <entries.json> [--out <file>]
//   node surface.mjs --root <dir> --entries <entries.json> --compare <snapshot.json>
//
// <dir> holds the node_modules to read. The entries name, per package, each
// export used ("SpaceClient"), a static ("SpaceClient.openSpace"), an
// instance member ("SpaceClient#createRecord", inherited ones included) or a
// type in a namespace ("SpaceReader.RepoPull"); and `files`, globs of
// declaration files (lexicon definitions) taken whole. Each is printed from
// its declarations without comments, so a change in a doc comment is not a
// change and a change in a signature is.
//
// --compare exits 1 when an entry is gone or its declaration changed, and
// prints each difference; an entry or file that is only new is reported and
// does not fail. Why the code must not rely on its type check alone: the
// helper passes most arguments to these packages `as never`, so tsc accepts
// a changed signature that this comparison does not.
import {createRequire} from 'node:module'
import {existsSync, readFileSync, readdirSync, writeFileSync} from 'node:fs'
import {join, relative, resolve} from 'node:path'
import {execFileSync} from 'node:child_process'
import {tmpdir} from 'node:os'
import {mkdtempSync, rmSync} from 'node:fs'

const args = process.argv.slice(2)
const opt = name => {
  const i = args.indexOf(name)
  return i >= 0 ? args[i + 1] : undefined
}
const root = resolve(opt('--root') ?? '.')
const entriesFile = opt('--entries')
const outFile = opt('--out')
const compareFile = opt('--compare')
if (!entriesFile) {
  console.error('usage: surface.mjs --root <dir> --entries <entries.json> [--out <file> | --compare <snapshot.json>]')
  process.exit(2)
}

// TypeScript from the tree being read, or else from beside this script.
const req = createRequire(join(root, 'package.json'))
let ts
try {
  ts = req('typescript')
} catch {
  ts = createRequire(import.meta.url)('typescript')
}

const entries = JSON.parse(readFileSync(entriesFile, 'utf8'))
const printer = ts.createPrinter({removeComments: true, newLine: ts.NewLineKind.LineFeed})
const norm = s => s.replace(/\r/g, '').replace(/[ \t]+$/gm, '').trim()

function pkgDir(name) {
  const dir = join(root, 'node_modules', name)
  return existsSync(join(dir, 'package.json')) ? dir : undefined
}

function typesEntry(dir) {
  const pkg = JSON.parse(readFileSync(join(dir, 'package.json'), 'utf8'))
  const dot = pkg.exports?.['.'] ?? pkg.exports
  const pick = e =>
    typeof e === 'string' ? e : e && (e.types ?? pick(e.import) ?? pick(e.node) ?? pick(e.default) ?? pick(e.require))
  const t = (typeof dot === 'object' && pick(dot)) || pkg.types || pkg.typings
  const file = t && t.endsWith('.d.ts') ? t : t ? t.replace(/\.(m|c)?js$/, '.d.ts') : 'index.d.ts'
  return {file: join(dir, file), version: pkg.version}
}

function printDecl(decl) {
  const sf = decl.getSourceFile()
  if (ts.isSourceFile(decl)) return norm(printer.printFile(decl))
  // A variable's statement, so the `declare const` and its type come along.
  let node = decl
  if (ts.isVariableDeclaration(node) && node.parent?.parent && ts.isVariableStatement(node.parent.parent)) {
    node = node.parent.parent
  }
  if (ts.isClassDeclaration(node) || ts.isInterfaceDeclaration(node)) {
    // The heading only (name, type parameters, heritage): members are entries.
    const text = printer.printNode(ts.EmitHint.Unspecified, node, sf)
    return norm(text.slice(0, text.indexOf('{')) + '{ … }')
  }
  if (ts.isModuleDeclaration(node)) return norm(`namespace ${node.name.getText(sf)} { … }`)
  return norm(printer.printNode(ts.EmitHint.Unspecified, node, sf))
}

function printSymbol(checker, sym) {
  if (sym.flags & ts.SymbolFlags.Alias) sym = checker.getAliasedSymbol(sym)
  const decls = sym.declarations ?? []
  if (!decls.length) return null
  return decls.map(printDecl).join('\n')
}

function resolvePath(checker, moduleSym, path) {
  // "A.b.c" through exports and static members; "A#m" an instance member.
  const [head, member] = path.split('#')
  const parts = head.split('.')
  let sym = checker.getExportsOfModule(moduleSym).find(s => s.name === parts[0])
  for (const part of parts.slice(1)) {
    if (!sym) return undefined
    if (sym.flags & ts.SymbolFlags.Alias) sym = checker.getAliasedSymbol(sym)
    const fromExports = sym.exports?.get(part) ??
      (sym.flags & (ts.SymbolFlags.Module | ts.SymbolFlags.ValueModule)
        ? checker.getExportsOfModule(sym).find(s => s.name === part)
        : undefined)
    if (fromExports) {
      sym = fromExports
      continue
    }
    const decl = sym.valueDeclaration ?? sym.declarations?.[0]
    if (!decl) return undefined
    const type = checker.getTypeOfSymbolAtLocation(sym, decl)
    sym = checker.getPropertyOfType(type, part)
  }
  if (member === undefined || !sym) return sym
  if (sym.flags & ts.SymbolFlags.Alias) sym = checker.getAliasedSymbol(sym)
  const instance = checker.getDeclaredTypeOfSymbol(sym)
  return checker.getPropertyOfType(instance, member)
}

function globFiles(dir, pattern) {
  // A literal directory, and `*` in the file name only.
  const at = pattern.lastIndexOf('/')
  const sub = join(dir, pattern.slice(0, at))
  const re = new RegExp('^' + pattern.slice(at + 1).replace(/[.+^${}()|[\]\\]/g, '\\$&').replace(/\*/g, '.*') + '$')
  if (!existsSync(sub)) return []
  return readdirSync(sub).filter(f => re.test(f)).sort().map(f => join(sub, f))
}

const surface = {packages: {}, entries: {}}
const rootFiles = []
const plan = []
for (const [name, spec] of Object.entries(entries.packages)) {
  const dir = pkgDir(name)
  if (!dir) {
    surface.packages[name] = null
    for (const e of spec.exports ?? []) surface.entries[`${name} ${e}`] = null
    continue
  }
  const {file, version} = typesEntry(dir)
  surface.packages[name] = version
  rootFiles.push(file)
  const files = (spec.files ?? []).flatMap(g => globFiles(dir, g))
  rootFiles.push(...files)
  plan.push({name, dir, file, spec, files})
}

const program = ts.createProgram(rootFiles, {
  allowJs: false,
  noEmit: true,
  skipLibCheck: true,
  module: ts.ModuleKind.NodeNext,
  moduleResolution: ts.ModuleResolutionKind.NodeNext,
  target: ts.ScriptTarget.ES2022,
})
const checker = program.getTypeChecker()

for (const {name, dir, file, spec, files} of plan) {
  const sf = program.getSourceFile(file)
  const moduleSym = sf && checker.getSymbolAtLocation(sf)
  for (const e of spec.exports ?? []) {
    const sym = moduleSym && resolvePath(checker, moduleSym, e)
    surface.entries[`${name} ${e}`] = sym ? printSymbol(checker, sym) : null
  }
  for (const f of files) {
    const fsf = program.getSourceFile(f)
    surface.entries[`${name} file:${relative(dir, f)}`] = fsf ? norm(printer.printFile(fsf)) : null
  }
}

if (!compareFile) {
  const text = JSON.stringify(surface, null, 2) + '\n'
  if (outFile) writeFileSync(outFile, text)
  else process.stdout.write(text)
  const missing = Object.entries(surface.entries).filter(([, v]) => v === null).map(([k]) => k)
  if (missing.length) {
    console.error(`surface: not found in this tree:\n  ${missing.join('\n  ')}`)
    process.exit(1)
  }
  process.exit(0)
}

// --- compare with a snapshot ---

const before = JSON.parse(readFileSync(compareFile, 'utf8'))
const diffText = (a, b) => {
  const d = mkdtempSync(join(tmpdir(), 'surface-'))
  try {
    writeFileSync(join(d, 'old'), a + '\n')
    writeFileSync(join(d, 'new'), b + '\n')
    try {
      execFileSync('diff', ['-u', '--label', 'old', '--label', 'new', join(d, 'old'), join(d, 'new')], {encoding: 'utf8'})
      return ''
    } catch (err) {
      return err.stdout
    }
  } finally {
    rmSync(d, {recursive: true, force: true})
  }
}

const changed = []
const gone = []
const added = []
for (const [k, v] of Object.entries(before.entries)) {
  const now = surface.entries[k]
  if (now === undefined || now === null) {
    // A file entry that was there and isn't: its lexicon went away or moved.
    if (v !== null) gone.push(k)
  } else if (v === null) {
    added.push(k)
  } else if (now !== v) {
    changed.push([k, diffText(v, now)])
  }
}
for (const k of Object.keys(surface.entries)) if (!(k in before.entries) && surface.entries[k] !== null) added.push(k)

console.log('packages:')
for (const name of new Set([...Object.keys(before.packages), ...Object.keys(surface.packages)])) {
  const a = before.packages[name] ?? '(none)'
  const b = surface.packages[name] ?? '(none)'
  console.log(`  ${name}: ${a}${a === b ? '' : ` -> ${b}`}`)
}
for (const k of gone) console.log(`\nGONE ${k}`)
for (const [k, d] of changed) console.log(`\nCHANGED ${k}\n${d}`)
for (const k of added) console.log(`\nnew (not used yet) ${k}`)
const total = Object.keys(before.entries).length
console.log(
  `\nsurface: ${total} entries compared; ${changed.length} changed, ${gone.length} gone, ${added.length} new`,
)
if (outFile) writeFileSync(outFile, JSON.stringify(surface, null, 2) + '\n')
process.exit(changed.length || gone.length ? 1 : 0)
