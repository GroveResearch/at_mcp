#!/bin/sh
# A release carries every command the README runs, executable, and the
# Spaces helper.
# Usage: scripts/release_executables_check.sh RELEASE_DIR
#
# The overlay scripts are how anyone actually uses the release. A release that
# built but shipped one missing or not executable is a broken download.
# foreground_boot_check.py runs bin/at_mcp and bin/at_mcp-accounts; at_mcp-connect
# and at_mcp-stdio are started by an agent client, so they are checked here.
set -eu
rel=$1
missing=0
for f in at_mcp at_mcp-accounts at_mcp-connect at_mcp-stdio; do
  if [ ! -f "$rel/bin/$f" ]; then
    echo "missing: bin/$f"; missing=1
  elif [ ! -x "$rel/bin/$f" ]; then
    echo "not executable: bin/$f"; missing=1
  fi
done
# The Spaces helper (scripts/build_spaces_helper.sh): sign-in by key, group
# feeds and invites run in it. A release built without it starts, but with
# Spaces off, which no boot check notices.
for f in at_mcp-spaces.mjs at_mcp-spaces.mjs.LEGAL.txt; do
  found=$(find "$rel/lib" -path "*/at_mcp-*/priv/spaces_helper/$f" -type f -size +0 2>/dev/null | head -n 1)
  [ -n "$found" ] || { echo "missing: lib/at_mcp-*/priv/spaces_helper/$f"; missing=1; }
done
[ "$missing" = 0 ] || exit 1
ls -l "$rel/bin"
