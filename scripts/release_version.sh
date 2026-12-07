#!/usr/bin/env bash
# The version a CI build is, from the ref it runs for.
#
# Usage: scripts/release_version.sh [--from-green-main]
#
# For a tag (GITHUB_REF_TYPE=tag), prints `RELEASE_VERSION=X.Y.Z` for
# "$GITHUB_ENV", taken from the tag `vX.Y.Z`, which mix.exs then builds as.
# Any other tag is refused: a release is cut by pushing `vX.Y.Z` and nothing
# else, so a typo must not publish. For anything else it prints nothing, and
# the build is mix.exs's development version.
#
# With --from-green-main, a tag is refused unless its commit (GITHUB_SHA) is
# on main, or on its own release branch `release/X.Y` (v0.5.0 on
# release/0.5, for a line cut apart from main), and a run of the `check`
# workflow passed for it in that branch's merge queue or on request on that
# branch, so only a commit that passed everything is released. A release
# branch counts only while a ruleset makes it take changes by pull request or
# merge queue, as main does, so nobody publishes by pushing to it. And a tag
# is refused unless its version is the next patch, minor or major after
# the newest other `vX.Y.Z` tag (after v0.2.11: v0.2.12, v0.3.0 or v1.0.0). A
# published version cannot really be taken back (Hex keeps it, a server may
# have fetched it), so a typo such as v0.2.21 or v0.21.0 stops here. That asks GitHub (gh, with
# GH_TOKEN and GITHUB_REPOSITORY; the token needs `actions: read`).
set -euo pipefail

if [ "${GITHUB_REF_TYPE:-}" != tag ]; then
  exit 0
fi

tag=${GITHUB_REF_NAME:?GITHUB_REF_NAME is not set}
if ! [[ "$tag" =~ ^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]]; then
  echo "the tag $tag is not a release tag: a release is v followed by X.Y.Z, such as v1.2.3" >&2
  exit 1
fi
version=${tag#v}

if [ "${1:-}" = --from-green-main ]; then
  sha=${GITHUB_SHA:?GITHUB_SHA is not set}
  repo=${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is not set}

  # The newest release tag other than this one; none before the first.
  newest=$(gh api "repos/$repo/tags" --paginate --jq '.[].name' |
    grep -E '^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$' | grep -v -x -F "$tag" |
    sed 's/^v//' | sort -t. -k1,1n -k2,2n -k3,3n | tail -n 1 || true)
  if [ -n "$newest" ]; then
    IFS=. read -r major minor patch <<<"$newest"
    next_patch="$major.$minor.$((patch + 1))"
    next_minor="$major.$((minor + 1)).0"
    next_major="$((major + 1)).0.0"
    case "$version" in
      "$next_patch" | "$next_minor" | "$next_major") ;;
      *)
        echo "$tag does not follow v$newest, the newest release tag: the next is v$next_patch, v$next_minor or v$next_major" >&2
        exit 1
        ;;
    esac
  fi

  # `behind` or `identical`: the commit is the branch's head or an
  # ancestor of it.
  on_branch() {
    local status
    status=$(gh api "repos/$repo/compare/$1...$sha" --jq .status 2>/dev/null) || return 1
    case "$status" in identical | behind) return 0 ;; *) return 1 ;; esac
  }

  release_branch="release/${version%.*}"
  if on_branch main; then
    branch=main
  elif on_branch "$release_branch"; then
    branch=$release_branch
    rules=$(gh api "repos/$repo/rules/branches/$release_branch" --jq '[.[].type] | join(" ")')
    case " $rules " in
      *" pull_request "* | *" merge_queue "*) ;;
      *)
        echo "$tag is on $release_branch, which no ruleset makes take changes by pull request or merge queue (its rules: ${rules:-none}); a maintainer protects release/* as main is before anything is released from it" >&2
        exit 1
        ;;
    esac
  else
    echo "$tag is on $sha, which is on neither main nor $release_branch; tag a commit of main, or of $release_branch for a line cut apart from main" >&2
    exit 1
  fi

  # A passing run for this commit in the branch's merge queue
  # (gh-readonly-queue/<branch>/...), or one requested on the branch.
  run=$(gh run list --repo "$repo" --workflow check --commit "$sha" --status success \
    --limit 50 --json databaseId,event,headBranch |
    jq -r --arg b "$branch" '[.[] | select((.event == "merge_group" and (.headBranch | startswith("gh-readonly-queue/" + $b + "/"))) or (.event == "workflow_dispatch" and .headBranch == $b))][0].databaseId // empty')
  if [ -z "$run" ]; then
    echo "no run of check passed for $sha in $branch's merge queue or on request on $branch; tag a commit that passed the merge queue, or run check there (gh workflow run check --ref $branch) and tag once it passes" >&2
    exit 1
  fi
  echo "$tag: $sha is on $branch and passed check in run $run" >&2
fi

echo "RELEASE_VERSION=$version"
