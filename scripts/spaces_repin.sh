#!/usr/bin/env bash
# Re-pins the Spaces helper (spaces_helper/) to other releases of Bluesky's
# Spaces and OAuth packages, and runs every check that says whether at_mcp
# still works with them (docs/spaces-repin.md is the runbook).
#
#   scripts/spaces_repin.sh (--version <v> | --tag <dist-tag> | --tarballs <dir>)
#       [--pkg <name>@<version>]... [--missing fail|keep|latest]
#       [--atproto-ref <commit|branch|tag> | --atproto-dir <built checkout>]
#       [--accept-surface] [--skip-mix] [--skip-e2e]
#       [--commit] [--pr] [--out <dir>]
#
# In order, each step logged under --out (default _build/spaces_repin):
#   pins      the new pins in spaces_helper/package.json and its lockfile
#             (scripts/spaces_repin_pins.mjs says how each is chosen)
#   helper    npm ci, the type check and the helper's tests
#   surface   the declarations of every export the helper uses, and the
#             lexicons of the space methods, compared with the snapshot of
#             the old pins (spaces_helper/surface); then how the parsers
#             read every `space:` scope and space URI form at_mcp uses
#   bundle    priv/spaces_helper/at_mcp-spaces.mjs, as the release ships it
#   mix       as CI's build and suite jobs run it: format, compile with
#             warnings as errors, the release the tests run, the official
#             MCP client packages, the whole `mix test --warnings-as-errors`,
#             and no test may skip
#   e2e       scripts/e2e.sh against the atproto tree --atproto-ref or
#             --atproto-dir names (default: ATPROTO_COMMIT there), on this
#             machine only
#
# Every step runs even when one before it failed, so one run reports
# everything; the script exits 1 if any failed. A changed surface fails the
# run; with --accept-surface (after a person read the differences) the
# snapshots are replaced with the new one instead.
#
# --commit commits the result on a new local branch beta-repin/at_mcp made
# from the current HEAD (or on that branch, if it is checked out); an existing
# one not checked out is refused (exit 2). --pr also pushes it and opens a draft
# pull request. Nothing is merged, tagged or released.
#
# Needs Node 22 and npm; for mix, Elixir 1.19.6 on OTP 28.5.0.10 (check.yml's
# pins); for e2e, what scripts/e2e.sh needs.
set -uo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"

pins_args=()
atproto_ref=
atproto_dir=
accept=0
skip_mix=0
skip_e2e=0
commit=0
pr=0
out=$root/_build/spaces_repin
choice=
while [ $# -gt 0 ]; do
  case $1 in
    --version | --tag | --tarballs) pins_args+=("$1" "$2"); choice="${1#--} $2"; shift 2 ;;
    --pkg | --missing) pins_args+=("$1" "$2"); shift 2 ;;
    --atproto-ref) atproto_ref=$2; shift 2 ;;
    --atproto-dir) atproto_dir=$2; shift 2 ;;
    --accept-surface) accept=1; shift ;;
    --skip-mix) skip_mix=1; shift ;;
    --skip-e2e) skip_e2e=1; shift ;;
    --commit) commit=1; shift ;;
    --pr) commit=1; pr=1; shift ;;
    --out) out=$2; shift 2 ;;
    -h | --help) sed -n '2,40p' "$0"; exit 0 ;;
    *) echo "spaces_repin: unknown argument $1" >&2; exit 2 ;;
  esac
done
[ -n "$choice" ] || { echo "spaces_repin: give --version, --tag or --tarballs" >&2; exit 2; }

# With --commit, the re-pin commit's parent is the head this runs on. A local
# beta-repin/at_mcp left from before would put it elsewhere, and a bare `git
# switch` would make one from origin's (#303's draft): refuse, before any step.
if [ "${commit:-0}" = 1 ] && [ "$(git rev-parse --abbrev-ref HEAD)" != beta-repin/at_mcp ] &&
  git show-ref --verify --quiet refs/heads/beta-repin/at_mcp; then
  echo "spaces_repin: the local branch beta-repin/at_mcp already exists; delete it, or run this on it" >&2
  exit 2
fi

mkdir -p "$out"
out=$(cd "$out" && pwd)
logs=$out/logs
rm -rf "$logs"
mkdir -p "$logs"
report=$out/report.md
results=()
failed=0

# step <name> <command...>: runs it with its output in logs/<name>.log, and
# records whether it passed.
step() {
  local name=$1
  shift
  echo "== $name"
  if "$@" >"$logs/$name.log" 2>&1; then
    results+=("| $name | pass | $(summary "$name") |")
    echo "   pass"
  else
    results+=("| $name | **FAIL** | $(summary "$name") (logs/$name.log) |")
    failed=1
    echo "   FAIL (tail of $logs/$name.log):"
    tail -n 25 "$logs/$name.log" | sed 's/^/   | /'
  fi
}
skipped() {
  results+=("| $1 | skipped | $2 |")
  echo "== $1: skipped ($2)"
}

# The one-line result of a step, from its log.
summary() {
  local log=$logs/$1.log
  case $1 in
    helper-test) grep -E '^ℹ (tests|pass|fail|skipped) ' "$log" | awk '{printf "%s %s ", $2, $3}' ;;
    surface) grep -E '^surface:' "$log" | tail -n 1 ;;
    parsers) grep -E '^parsers:' "$log" | tail -n 1 ;;
    mix-test | e2e) grep -E '^[0-9]+ tests?, [0-9]+ failures?' "$log" | tail -n 1 ;;
    *) echo ;;
  esac
}

# A suite's ExUnit summary must exist and show no skips, as in check.yml.
no_skips() {
  local s
  s=$(grep -E '^[0-9]+ tests?, [0-9]+ failures?' "$1" | tail -n 1)
  [ -n "$s" ] || { echo "no ExUnit summary in $1"; return 1; }
  if echo "$s" | grep -qE '[1-9][0-9]* skipped'; then echo "skipped tests: $s"; return 1; fi
}

helper=$root/spaces_helper
surface=$helper/surface
cp "$helper/package.json" "$out/package.json.old"
cp "$helper/package-lock.json" "$out/package-lock.json.old"
cp "$surface/pinned.json" "$out/surface.old.json"

# --- pins ---

pins() {
  node scripts/spaces_repin_pins.mjs --package-json "$helper/package.json" "${pins_args[@]}" --write >"$out/pins.json" &&
    cat "$out/pins.json" &&
    (cd "$helper" && npm install --no-audit --no-fund --ignore-scripts --loglevel=error)
}
step pins pins

# --- the helper ---

step helper-ci bash -c "cd '$helper' && npm ci --no-audit --no-fund --loglevel=error"
step helper-check bash -c "cd '$helper' && npm run -s check"
step helper-test bash -c "cd '$helper' && npm test"

# --- the surface ---

surface_step() {
  node "$surface/surface.mjs" --root "$helper" --entries "$surface/entries.json" \
    --compare "$surface/pinned.json" --out "$out/surface.new.json"
}
parsers_step() {
  node "$surface/parsers.mjs" --root "$helper" --compare "$surface/parsers-pinned.json" --out "$out/parsers.new.json"
}
step surface surface_step
step parsers parsers_step
if [ "$accept" = 1 ]; then
  cp "$out/surface.new.json" "$surface/pinned.json"
  cp "$out/parsers.new.json" "$surface/parsers-pinned.json"
  echo "   snapshots replaced (--accept-surface)"
fi

step bundle bash -c "cd '$helper' && npm run -s build && ls -l '$root/priv/spaces_helper/'"

# --- the Elixir suite, as CI runs it ---

if [ "$skip_mix" = 1 ]; then
  skipped mix "--skip-mix"
else
  mcp=$out/mcp
  step mix-deps mix deps.get
  step mix-format env MIX_ENV=test mix format --check-formatted
  step mix-compile bash -c "rm -rf _build/test/lib/at_mcp && MIX_ENV=test mix compile --warnings-as-errors"
  step mix-release bash -c "rm -rf _build/prod/rel && MIX_ENV=prod mix release --overwrite"
  step mcp-clients npm install --prefix "$mcp" --ignore-scripts --no-audit --no-fund --loglevel=error \
    @modelcontextprotocol/sdk@1.29.0 @modelcontextprotocol/client@2.0.0
  mix_test() {
    # e2e's own settings are AT_MCP_* names the release refuses at boot
    # (AtMcp checks every AT_MCP_* variable against docs/settings.md).
    env -u AT_MCP_E2E_DIR -u AT_MCP_E2E_ATPROTO_REF -u AT_MCP_E2E_ATPROTO_DIR -u AT_MCP_E2E_ATPROTO_REPO \
      MIX_ENV=test \
      MCP_SDK_PATH=$mcp/node_modules/@modelcontextprotocol/sdk \
      MCP_CLIENT_PATH=$mcp/node_modules/@modelcontextprotocol/client \
      TEST_ACCOUNT_RELEASE=$root/_build/prod/rel/at_mcp \
      TEST_CONNECT_RELEASE=$root/_build/prod/rel/at_mcp/bin/at_mcp-connect \
      mix test --warnings-as-errors
    local rc=$?
    no_skips "$logs/mix-test.log" || return 1
    return $rc
  }
  step mix-test mix_test
fi

# --- end to end, on this machine ---

if [ "$skip_e2e" = 1 ]; then
  skipped e2e "--skip-e2e"
else
  e2e() {
    local env=()
    [ -n "$atproto_ref" ] && env+=("AT_MCP_E2E_ATPROTO_REF=$atproto_ref")
    [ -n "$atproto_dir" ] && env+=("AT_MCP_E2E_ATPROTO_DIR=$atproto_dir")
    env ${env[@]+"${env[@]}"} scripts/e2e.sh --warnings-as-errors
    local rc=$?
    no_skips "$logs/e2e.log" || return 1
    return $rc
  }
  step e2e e2e
fi

# --- the report ---

{
  echo "# Spaces helper re-pin: $choice"
  echo
  echo "$(date -u '+%Y-%m-%d %H:%M UTC'), at_mcp $(git rev-parse --short HEAD)"
  echo
  echo "## Pins"
  echo
  echo "| package | old | new |"
  echo "| --- | --- | --- |"
  node -e '
    const p = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"))
    for (const [k, v] of Object.entries(p.old)) {
      const n = p.new[k] ?? "(unchanged)"
      console.log(`| ${k} | ${v} | ${n === v ? "same" : n.replace(/^file:.*\//, "file:")} |`)
    }' "$out/pins.json" 2>/dev/null || echo "| (pins failed) | | |"
  echo
  echo "Resolved in the lockfile (every @atproto package):"
  echo
  echo '```'
  node -e '
    const read = f => JSON.parse(require("fs").readFileSync(f, "utf8")).packages
    const a = read(process.argv[1]), b = read(process.argv[2])
    const names = [...new Set([...Object.keys(a), ...Object.keys(b)])].filter(k => /node_modules\/@atproto/.test(k)).sort()
    let same = 0
    for (const k of names) {
      const x = a[k]?.version ?? "-", y = b[k]?.version ?? "-"
      if (x === y) same++
      else console.log(`${k.replace(/^.*node_modules\//, "")}: ${x} -> ${y}`)
    }
    console.log(`(${same} unchanged)`)' "$out/package-lock.json.old" "$helper/package-lock.json"
  echo '```'
  echo
  echo "## Results"
  echo
  echo "| step | result | summary |"
  echo "| --- | --- | --- |"
  printf '%s\n' "${results[@]}"
  echo
  echo "## API surface"
  echo
  echo '```diff'
  sed -n '/^packages:/,$p' "$logs/surface.log" 2>/dev/null
  echo '```'
  echo
  echo '```'
  cat "$logs/parsers.log" 2>/dev/null
  echo '```'
} >"$report"

echo
echo "report: $report"

# --- the branch ---

if [ "$commit" = 1 ]; then
  branch=beta-repin/at_mcp
  current=$(git rev-parse --abbrev-ref HEAD)
  if [ "$current" != "$branch" ]; then
    # Checked before any step ran (see the arguments).
    git switch --no-guess -c "$branch"
  fi
  git add spaces_helper/package.json spaces_helper/package-lock.json spaces_helper/surface
  if git diff --cached --quiet; then
    echo "nothing to commit: the pins are unchanged"
  else
    status=$([ "$failed" = 0 ] && echo "every check passed" || echo "some checks failed; see the pull request")
    git commit -q -F - <<EOF
Re-pin the Spaces helper to $choice

$status.

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>
EOF
    git log --oneline -1
  fi
  if [ "$pr" = 1 ]; then
    git push -u origin "$branch"
    if gh pr view "$branch" >/dev/null 2>&1; then
      gh pr comment "$branch" --body-file "$report"
    else
      body=$out/pr-body.md
      {
        echo "Re-pins the Spaces helper to the published Spaces release ($choice), as decisions.md's \"Spaces\" asks before a release."
        echo
        echo "Draft: for review. Made with scripts/spaces_repin.sh; its report:"
        echo
        cat "$report"
        echo
        echo "🤖 Generated with [Claude Code](https://claude.com/claude-code)"
      } >"$body"
      gh pr create --draft --head "$branch" --title "Spaces: re-pin the helper to $choice" --body-file "$body"
    fi
  fi
fi

exit "$failed"
