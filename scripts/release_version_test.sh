#!/usr/bin/env bash
# scripts/release_version.sh takes a good tag's version and refuses a bad tag,
# a commit off main (or its own protected release branch) and one with no
# passing run there, with `gh` replaced by a stub that answers as GitHub would.
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
script="$here/release_version.sh"
stub=$(mktemp -d)
trap 'rm -rf "$stub"' EXIT

# The stub answers `gh api .../tags` with $TAGS (space-separated, one per
# line out), `gh api .../compare/main...` with $COMPARE,
# `.../compare/release/...` with $COMPARE_RELEASE, `.../rules/branches/...`
# with $RULES (each already filtered as the script's --jq would leave it),
# and `gh run list` with $RUNS, the JSON GitHub gives, which the script
# filters itself. $RUN=N is short for one merge-queue run of main.
cat >"$stub/gh" <<'EOF'
#!/usr/bin/env bash
case "$1 $2" in
  api\ */tags) for t in ${TAGS:-}; do echo "$t"; done ;;
  api\ */compare/main...*) echo "$COMPARE" ;;
  api\ */compare/release/*) [ -n "${COMPARE_RELEASE:-}" ] || exit 1; echo "$COMPARE_RELEASE" ;;
  api\ */rules/branches/*) echo "${RULES:-}" ;;
  run\ *)
    if [ -n "${RUNS:-}" ]; then echo "$RUNS"
    elif [ -n "${RUN:-}" ]; then echo "[{\"databaseId\":$RUN,\"event\":\"merge_group\",\"headBranch\":\"gh-readonly-queue/main/pr-1-abc\"}]"
    else echo "[]"; fi ;;
  *) exit 2 ;;
esac
EOF
chmod +x "$stub/gh"

failures=0
check() { # NAME EXPECTED_STATUS EXPECTED_STDOUT ENV... -- ARGS...
  local name=$1 want_status=$2 want_out=$3
  shift 3
  local envs=()
  while [ "$1" != -- ]; do envs+=("$1"); shift; done
  shift
  local out status
  out=$(env PATH="$stub:$PATH" GITHUB_SHA=abc GITHUB_REPOSITORY=o/r "${envs[@]}" \
    "$script" "$@" 2>/dev/null)
  status=$?
  if [ "$status" = "$want_status" ] && [ "$out" = "$want_out" ]; then
    echo "ok   $name"
  else
    echo "FAIL $name: status $status, output '$out' (wanted $want_status, '$want_out')"
    failures=$((failures + 1))
  fi
}

check "a branch build has no release version" 0 "" GITHUB_REF_TYPE=branch GITHUB_REF_NAME=main --
check "a good tag gives its version" 0 "RELEASE_VERSION=1.2.3" GITHUB_REF_TYPE=tag GITHUB_REF_NAME=v1.2.3 --
check "a zero component is a version" 0 "RELEASE_VERSION=0.10.0" GITHUB_REF_TYPE=tag GITHUB_REF_NAME=v0.10.0 --
for bad in 1.2.3 v1.2 v1.2.3.4 v01.2.3 v1.2.3-rc.1 v1.2.3+build vX.Y.Z "v1.2.3 " legacy-v0.1.2; do
  check "refuses the tag '$bad'" 1 "" GITHUB_REF_TYPE=tag "GITHUB_REF_NAME=$bad" --
done
check "a green commit of main is released" 0 "RELEASE_VERSION=1.2.3" \
  GITHUB_REF_TYPE=tag GITHUB_REF_NAME=v1.2.3 COMPARE=identical RUN=42 -- --from-green-main
check "an older green commit of main is released" 0 "RELEASE_VERSION=1.2.3" \
  GITHUB_REF_TYPE=tag GITHUB_REF_NAME=v1.2.3 COMPARE=behind RUN=42 -- --from-green-main
check "refuses a commit not on main" 1 "" \
  GITHUB_REF_TYPE=tag GITHUB_REF_NAME=v1.2.3 COMPARE=ahead RUN=42 -- --from-green-main
check "refuses a commit that diverged from main" 1 "" \
  GITHUB_REF_TYPE=tag GITHUB_REF_NAME=v1.2.3 COMPARE=diverged RUN=42 -- --from-green-main
check "refuses a commit of main with no passing run" 1 "" \
  GITHUB_REF_TYPE=tag GITHUB_REF_NAME=v1.2.3 COMPARE=identical RUN= -- --from-green-main
check "refuses a bad tag before asking GitHub" 1 "" \
  GITHUB_REF_TYPE=tag GITHUB_REF_NAME=v1.2 COMPARE=identical RUN=42 -- --from-green-main

# A release branch, release/X.Y, for a line cut apart from main: the tag's
# own X.Y, protected as main is, with a passing run on that branch.
dispatched='[{"databaseId":7,"event":"workflow_dispatch","headBranch":"release/0.5"}]'
queued='[{"databaseId":8,"event":"merge_group","headBranch":"gh-readonly-queue/release/0.5/pr-9-abc"}]'
check "a green commit of a protected release/0.5 is released as 0.5.0" 0 "RELEASE_VERSION=0.5.0" \
  GITHUB_REF_TYPE=tag GITHUB_REF_NAME=v0.5.0 COMPARE=ahead COMPARE_RELEASE=identical "RULES=pull_request" "RUNS=$dispatched" -- --from-green-main
check "one that passed release/0.5's merge queue too" 0 "RELEASE_VERSION=0.5.1" \
  GITHUB_REF_TYPE=tag GITHUB_REF_NAME=v0.5.1 COMPARE=diverged COMPARE_RELEASE=behind "RULES=deletion merge_queue" "RUNS=$queued" -- --from-green-main
check "refuses a release branch no ruleset protects" 1 "" \
  GITHUB_REF_TYPE=tag GITHUB_REF_NAME=v0.5.0 COMPARE=ahead COMPARE_RELEASE=identical "RULES=deletion non_fast_forward" "RUNS=$dispatched" -- --from-green-main
check "refuses a commit on another line's release branch" 1 "" \
  GITHUB_REF_TYPE=tag GITHUB_REF_NAME=v0.6.0 COMPARE=ahead "RULES=pull_request" "RUNS=$dispatched" -- --from-green-main
check "refuses a release-branch commit whose passing run was on main" 1 "" \
  GITHUB_REF_TYPE=tag GITHUB_REF_NAME=v0.5.0 COMPARE=ahead COMPARE_RELEASE=identical "RULES=pull_request" RUN=42 -- --from-green-main
check "refuses a main commit whose only passing run was on a release branch" 1 "" \
  GITHUB_REF_TYPE=tag GITHUB_REF_NAME=v1.2.3 COMPARE=identical "RUNS=$dispatched" -- --from-green-main
check "refuses a run requested on another branch" 1 "" \
  GITHUB_REF_TYPE=tag GITHUB_REF_NAME=v1.2.3 COMPARE=identical 'RUNS=[{"databaseId":5,"event":"workflow_dispatch","headBranch":"feature"}]' -- --from-green-main
check "refuses a pull request's run" 1 "" \
  GITHUB_REF_TYPE=tag GITHUB_REF_NAME=v1.2.3 COMPARE=identical 'RUNS=[{"databaseId":5,"event":"pull_request","headBranch":"main"}]' -- --from-green-main

# After v0.2.11 (the pushed tag itself is listed too, and build-named and
# other tags are not release tags), only the next patch, minor or major.
tags="v0.1.0-abc1234 legacy-v0.1.2 v0.2.9 v0.2.11 v0.2.10"
for good in v0.2.12 v0.3.0 v1.0.0; do
  check "after v0.2.11, $good is released" 0 "RELEASE_VERSION=${good#v}" \
    GITHUB_REF_TYPE=tag "GITHUB_REF_NAME=$good" "TAGS=$tags $good" COMPARE=identical RUN=42 -- --from-green-main
done
for bad in v0.2.10 v0.2.13 v0.2.21 v0.21.0 v0.3.1 v1.0.1 v2.0.0 v0.1.99; do
  check "after v0.2.11, refuses $bad" 1 "" \
    GITHUB_REF_TYPE=tag "GITHUB_REF_NAME=$bad" "TAGS=$tags $bad" COMPARE=identical RUN=42 -- --from-green-main
done
check "the first release tag may be any version" 0 "RELEASE_VERSION=0.2.0" \
  GITHUB_REF_TYPE=tag GITHUB_REF_NAME=v0.2.0 "TAGS=v0.2.0 legacy-v0.1.2" COMPARE=identical RUN=42 -- --from-green-main
check "re-running the newest tag's build is allowed" 0 "RELEASE_VERSION=0.2.12" \
  GITHUB_REF_TYPE=tag GITHUB_REF_NAME=v0.2.12 "TAGS=$tags v0.2.12" COMPARE=identical RUN=42 -- --from-green-main

[ "$failures" = 0 ] || exit 1
