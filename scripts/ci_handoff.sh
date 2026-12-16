#!/usr/bin/env bash
# Hands a file from one job of a check.yml run to a later job of the same run,
# on the grove runner's own disk. GitHub's artifact storage is not used: the
# organisation's storage is gone for good, so nothing here may need it. Grove
# is one machine running one job at a time, so every job of a run sees the
# same disk; nothing here works across machines, and nothing is meant to.
#
#   ci_handoff.sh put NAME FILE      keep FILE as NAME for this run and attempt;
#                                    prints FILE's sha256 (pass it on as a job output)
#   ci_handoff.sh get NAME SHA256 DEST
#                                    copy NAME, as put by this run, to DEST, only if
#                                    its sha256 is SHA256; refuses anything else
#   ci_handoff.sh clean              remove everything this run kept
#
# A file lives under $AT_MCP_HANDOFF_ROOT (default /var/tmp/at_mcp-ci), in
# <run id>/<attempt>/NAME. `get` looks from this attempt back to the first,
# because re-running a failed job runs it as a new attempt while the job that
# put the file keeps its earlier one; the sha256 names exactly which file it
# wants. The runner's after-job cleanup removes the workspace and RUNNER_TEMP,
# not this folder: the run's last job calls `clean`, and `put` removes the
# folders of runs older than three days (a failed run that was never re-run).
set -euo pipefail

root=${AT_MCP_HANDOFF_ROOT:-/var/tmp/at_mcp-ci}
usage() { sed -n '7,13p' "$0" >&2; exit 2; }
: "${GITHUB_RUN_ID:?set GITHUB_RUN_ID}" "${GITHUB_RUN_ATTEMPT:?set GITHUB_RUN_ATTEMPT}"
case "$GITHUB_RUN_ID$GITHUB_RUN_ATTEMPT" in *[!0-9]*) echo "run id and attempt must be numbers" >&2; exit 2 ;; esac
run="$root/$GITHUB_RUN_ID"

case "${1:-}" in
  put)
    [ $# -eq 3 ] || usage
    name=$2 file=$3
    case "$name" in ''|*/*|.*) echo "bad name: $name" >&2; exit 2 ;; esac
    test -f "$file" || { echo "no file at $file" >&2; exit 1; }
    mkdir -p "$root"
    find "$root" -mindepth 1 -maxdepth 1 -type d -mtime +3 -exec rm -rf {} +
    dir="$run/$GITHUB_RUN_ATTEMPT"
    mkdir -p "$dir"
    cp -- "$file" "$dir/.$name.$$"
    mv -f -- "$dir/.$name.$$" "$dir/$name"
    sha256sum -- "$dir/$name" | cut -d' ' -f1
    ;;
  get)
    [ $# -eq 4 ] || usage
    name=$2 want=$3 dest=$4
    case "$name" in ''|*/*|.*) echo "bad name: $name" >&2; exit 2 ;; esac
    [[ "$want" =~ ^[0-9a-f]{64}$ ]] || { echo "not a sha256: '$want'" >&2; exit 1; }
    attempt=$GITHUB_RUN_ATTEMPT
    while [ "$attempt" -ge 1 ]; do
      f="$run/$attempt/$name"
      if [ -f "$f" ]; then
        cp -- "$f" "$dest.part"
        got=$(sha256sum -- "$dest.part" | cut -d' ' -f1)
        if [ "$got" = "$want" ]; then
          mv -f -- "$dest.part" "$dest"
          echo "$name from attempt $attempt, sha256 $got" >&2
          exit 0
        fi
        rm -f -- "$dest.part"
        echo "attempt $attempt's $name has sha256 $got, not $want" >&2
      fi
      attempt=$((attempt - 1))
    done
    echo "no $name with sha256 $want in run $GITHUB_RUN_ID (looked in $run)" >&2
    exit 1
    ;;
  clean)
    [ $# -eq 1 ] || usage
    rm -rf -- "$run"
    ;;
  *) usage ;;
esac
