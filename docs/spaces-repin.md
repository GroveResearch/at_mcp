# Re-pinning the Spaces helper

The Spaces helper (`spaces_helper/`) pins Bluesky's `spaces-alpha` packages.
decisions.md ("Spaces") makes re-pinning to the published Spaces release a
condition for releasing it. `scripts/spaces_repin.sh` does the re-pin and
runs every check that says whether at_mcp still works. This page says how to
run it and what to do with what it finds.

## What it checks

| step | what | passes when |
| --- | --- | --- |
| pins | each `@atproto/*` and `@atproto-labs/*` dependency re-pinned (`scripts/spaces_repin_pins.mjs`), lockfile regenerated | every package has a version for the choice |
| helper-ci, helper-check, helper-test | `npm ci`, `tsc --noEmit`, `npm test` | all pass (33 tests at the alpha) |
| surface | the declarations of every export the helper uses, and every space lexicon, against `spaces_helper/surface/pinned.json` | nothing changed or went away |
| parsers | every `space:` scope at_mcp uses, as `@atproto/oauth-scopes` parses it, and the space URI forms, as `@atproto/syntax` parses them, against `parsers-pinned.json` | every parse unchanged |
| bundle | `priv/spaces_helper/at_mcp-spaces.mjs` | it builds |
| mix-* | as check.yml's build and suite jobs: format, compile with warnings as errors, the release, the official MCP clients, the whole `mix test --warnings-as-errors` | passes, and no test skipped |
| e2e | `scripts/e2e.sh --warnings-as-errors` on this machine | passes, and no test skipped |

The surface check exists because the helper hands most arguments to these
packages `as never`, so the type check alone does not see a changed
signature. To change what it covers, edit `spaces_helper/surface/entries.json`
(exports and lexicon files) or `parsers.json` (scopes and URIs).

## Running it

```sh
# Elixir 1.19.6 on OTP 28.5.0.9, Node 22+, and for e2e Postgres and Redis
# binaries on PATH (or DB_POSTGRES_URL and REDIS_HOST on localhost)
scripts/spaces_repin.sh --tag beta --atproto-ref <release tag or commit>
scripts/spaces_repin.sh --version 0.1.0 --pkg @atproto/oauth-client-node@0.6.0
scripts/spaces_repin.sh --tarballs <dir of packed atproto packages>   # a trial
```

- `--tag` takes each package's version from that dist-tag; a package
  without the tag fails the run unless `--missing keep` (keep its pin) or
  `--missing latest`.
- `--tarballs` pins packed builds (`pnpm -r pack` in an atproto checkout)
  and overrides every packed package, so siblings never come from the
  registry. Don't commit such a run.
- `--atproto-ref` (or `--atproto-dir`, a built checkout) is the tree e2e
  builds its network from (`scripts/e2e.sh`, "AT_MCP_E2E_ATPROTO_REF"); it
  defaults to `ATPROTO_COMMIT`. The fixtures stay those of `ATPROTO_COMMIT`.
- `--skip-mix` and `--skip-e2e` give a quick first look.
- The report is `_build/spaces_repin/report.md`, each step's log beside it.

The script runs every step even after one fails, and exits 1 if any did.

## When it fails

1. **pins**: the release may use other names or versions per package. Look
   at `npm view <name> dist-tags`, then pass `--pkg` for each one, or
   `--missing`.
2. **surface**: read each `CHANGED` and `GONE` diff, and find the helper code
   that uses it (`spaces_helper/src`; entries name the export, e.g.
   `SpaceClient#pullRepo`). Change the helper, then run again with
   `--accept-surface` to take the new snapshot. A changed lexicon file is a
   wire change: check at_mcp's own calls of that method too
   (`lib/at_mcp/spaces.ex`).
3. **parsers**: a scope that parses differently can change what an OAuth
   grant allows. Fix the scope in `lib/` before accepting it.
4. **helper-test, mix-test, e2e**: the logs say which test. Spaces tests in
   mix use a fake helper and the helper's own scope parser, so a failure
   there after a clean surface usually means a changed scope parse.

## Committing

`--commit` commits the pins, lockfile and snapshots on `beta-repin/at_mcp`:
a new local branch made from the head the script runs on, so that head is
the commit's parent (or that branch itself, if it is checked out). If a local
`beta-repin/at_mcp` already exists and isn't checked out, the script exits 2
before any step: delete it, or check it out. With nothing changed it makes no
commit, and the branch is the head it ran on.
`--pr` also pushes it and opens a draft pull request with the report. The
script never merges, tags or releases. Before that pull request is ready,
update decisions.md "Spaces" (the pinned version, and whether it is still a
draft) and the CHANGELOG.
