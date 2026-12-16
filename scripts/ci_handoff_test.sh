#!/usr/bin/env bash
# scripts/ci_handoff.sh: a file put in one attempt is got only with its own
# sha256, from that attempt or a later one, and clean removes the run's files.
set -euo pipefail
h="$(cd "$(dirname "$0")" && pwd)/ci_handoff.sh"
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
export AT_MCP_HANDOFF_ROOT="$tmp/root" GITHUB_RUN_ID=42 GITHUB_RUN_ATTEMPT=1
fail() { echo "FAIL: $*" >&2; exit 1; }

echo one > "$tmp/a"
sha=$("$h" put a "$tmp/a")
[ "$sha" = "$(sha256sum "$tmp/a" | cut -d' ' -f1)" ] || fail "put prints the file's sha256"
"$h" get a "$sha" "$tmp/out" 2>/dev/null && cmp -s "$tmp/a" "$tmp/out" || fail "get returns what put kept"
"$h" get a "$(printf '0%.0s' {1..64})" "$tmp/bad" 2>/dev/null && fail "get refuses a different sha256"
[ ! -e "$tmp/bad" ] && [ ! -e "$tmp/bad.part" ] || fail "a refused get leaves nothing at DEST"
"$h" get a not-a-sha "$tmp/bad" 2>/dev/null && fail "get refuses a malformed sha256"
"$h" put ../x "$tmp/a" >/dev/null 2>&1 && fail "put refuses a name with a slash"

# A re-run job is a later attempt; the file stays in the attempt that put it.
GITHUB_RUN_ATTEMPT=3 "$h" get a "$sha" "$tmp/out3" 2>/dev/null || fail "a later attempt finds an earlier attempt's file"
# A re-run of the job that puts it wins over the first attempt's, by sha256.
echo two > "$tmp/b"
sha2=$(GITHUB_RUN_ATTEMPT=2 "$h" put a "$tmp/b")
GITHUB_RUN_ATTEMPT=3 "$h" get a "$sha2" "$tmp/out4" 2>/dev/null && cmp -s "$tmp/b" "$tmp/out4" || fail "the asked-for sha256 decides"
GITHUB_RUN_ATTEMPT=1 "$h" get a "$sha2" "$tmp/out5" 2>/dev/null && fail "an earlier attempt never sees a later one's file"
# Another run's files are not this run's.
GITHUB_RUN_ID=43 "$h" get a "$sha" "$tmp/out6" 2>/dev/null && fail "another run's file"

# put drops runs older than three days; clean drops this run.
mkdir -p "$AT_MCP_HANDOFF_ROOT/7/1" && touch -d '5 days ago' "$AT_MCP_HANDOFF_ROOT/7"
GITHUB_RUN_ID=44 "$h" put a "$tmp/a" >/dev/null
[ ! -e "$AT_MCP_HANDOFF_ROOT/7" ] || fail "put removes runs older than three days"
[ -e "$AT_MCP_HANDOFF_ROOT/42" ] || fail "put keeps recent runs"
"$h" clean
[ ! -e "$AT_MCP_HANDOFF_ROOT/42" ] && [ -e "$AT_MCP_HANDOFF_ROOT/44" ] || fail "clean removes this run only"
echo "ci_handoff: ok"
