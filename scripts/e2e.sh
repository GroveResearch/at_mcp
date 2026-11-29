#!/usr/bin/env bash
# End-to-end round trips: every write tool against upstream's reference PDS
# and AppView, running on this machine (test/e2e, CONTRIBUTING.md "End-to-end
# round trips").
#
#   scripts/e2e.sh [mix test arguments]
#   scripts/e2e.sh --build-only
#
# Builds `@atproto/dev-env` from the atproto commit the vendored lexicons come
# from (once; kept under AT_MCP_E2E_DIR, default _build/e2e), or from another
# tree (below); given
# --build-only, it stops there, which is how cache.yml keeps the build for CI.
# Otherwise it starts a private Postgres and Redis unless DB_POSTGRES_URL and
# REDIS_HOST name running ones, runs `mix test --only e2e`, which starts the
# network and stops it when the suite ends, and stops what it started.
# Everything listens on localhost; the network reaches nothing beyond it.
#
# The network's tree is ATPROTO_COMMIT unless one of these names another,
# such as a Spaces release of atproto:
#
#   AT_MCP_E2E_ATPROTO_REF   a commit, branch or tag of AT_MCP_E2E_ATPROTO_REPO
#                            (default upstream), built once per commit under
#                            AT_MCP_E2E_DIR/atproto-<commit>
#   AT_MCP_E2E_ATPROTO_DIR   an atproto checkout already built; used as is
#
# test/fixtures/lexicons stay those of ATPROTO_COMMIT either way.
#
# Needs git, Node 22.19 or later, pnpm 11.11.0, and, without DB_POSTGRES_URL
# and REDIS_HOST, initdb, pg_ctl and redis-server on PATH.
set -euo pipefail

# The atproto commit test/fixtures/lexicons were copied from. CI's cache key
# reads this line (check.yml, cache.yml).
ATPROTO_COMMIT=9f66a7e54b030700c03eda0bdbf35ffe756f4cd8

root=$(cd "$(dirname "$0")/.." && pwd)
work=${AT_MCP_E2E_DIR:-$root/_build/e2e}
repo=${AT_MCP_E2E_ATPROTO_REPO:-https://github.com/bluesky-social/atproto.git}
mkdir -p "$work"

need() {
  command -v "$1" >/dev/null 2>&1 || {
    echo "e2e: $1 is not on PATH; $2" >&2
    exit 1
  }
}

need git "it fetches the atproto checkout"
need node "Node 22.19 or later runs the network"
need pnpm "pnpm 11.11.0 builds the atproto checkout"

# atproto's build (its translation catalogs) needs Node 22.19 or later.
node -e '
  const [major, minor] = process.versions.node.split(".").map(Number)
  if (major < 22 || (major === 22 && minor < 19)) {
    console.error(`e2e: Node ${process.versions.node} is too old; atproto needs 22.19 or later`)
    process.exit(1)
  }'

# --- the reference network's code, built once per commit ---

if [ -n "${AT_MCP_E2E_ATPROTO_DIR:-}" ]; then
  atproto=$(cd "$AT_MCP_E2E_ATPROTO_DIR" && pwd)
  [ -f "$atproto/packages/dev-env/dist/index.js" ] || {
    echo "e2e: $atproto has no built packages/dev-env (pnpm build there first)" >&2
    exit 1
  }
  commit=$(git -C "$atproto" rev-parse HEAD 2>/dev/null || echo unknown)
  echo "e2e: atproto tree $atproto ($commit), as given"
else
  ref=${AT_MCP_E2E_ATPROTO_REF:-$ATPROTO_COMMIT}
  if [[ $ref =~ ^[0-9a-f]{40}$ ]]; then
    commit=$ref
  else
    commit=$(git ls-remote "$repo" "$ref" "refs/tags/$ref^{}" | awk 'NR == 1 { print $1 }')
    [ -n "$commit" ] || { echo "e2e: $repo has no ref $ref" >&2; exit 1; }
    echo "e2e: atproto $ref is $commit"
  fi
  # The default tree keeps the path CI caches.
  if [ "$commit" = "$ATPROTO_COMMIT" ]; then atproto=$work/atproto; else atproto=$work/atproto-$commit; fi
fi

if [ -z "${AT_MCP_E2E_ATPROTO_DIR:-}" ] && [ ! -f "$atproto/.built-$commit" ]; then
  echo "e2e: building atproto at $commit in $atproto"
  rm -rf "$atproto"
  mkdir -p "$atproto"
  git -C "$atproto" init -q
  git -C "$atproto" fetch -q --depth 1 "$repo" "$commit"
  git -C "$atproto" checkout -q FETCH_HEAD
  # The pnpm the tree's package.json asks for, when it isn't the one on PATH:
  # a newer atproto tree may need a newer pnpm than ATPROTO_COMMIT's 11.11.0.
  want=$(node -e '
    const p = require(process.argv[1])
    const v = p.devEngines?.packageManager?.version ?? (p.packageManager ?? "").split("@")[1] ?? ""
    console.log(v.split("+")[0])' "$atproto/package.json")
  pnpm_path=$PATH
  if [ -n "$want" ] && [ "$(pnpm --version)" != "$want" ]; then
    # On PATH for the build, whose own scripts run `pnpm` too.
    echo "e2e: this tree asks for pnpm $want; installing it under $work"
    [ -x "$work/pnpm-$want/node_modules/.bin/pnpm" ] ||
      (cd "$work" && npm install --prefix "$work/pnpm-$want" --no-audit --no-fund --loglevel=error "pnpm@$want")
    pnpm_path=$work/pnpm-$want/node_modules/.bin:$PATH
  fi
  # Puppeteer's browser is for atproto's own browser tests, not the network.
  # pnpm's package store is kept beside the checkout, not in $HOME.
  (cd "$atproto" && export PATH=$pnpm_path &&
    PUPPETEER_SKIP_DOWNLOAD=1 pnpm install --frozen-lockfile --store-dir "$work/pnpm-store" &&
    pnpm build)
  touch "$atproto/.built-$commit"
fi

[ "${1:-}" = --build-only ] && exit 0

export AT_MCP_E2E_DEV_ENV=$atproto/packages/dev-env

# --- Postgres and Redis, unless given ---

started=()
run=
cleanup() {
  for service in ${started[@]+"${started[@]}"}; do
    case $service in
      postgres) pg_ctl -D "$run/pg" -m fast stop >/dev/null 2>&1 || true ;;
      redis) redis-cli -h 127.0.0.1 -p "$redis_port" shutdown nosave >/dev/null 2>&1 || true ;;
    esac
  done
  [ -n "${run:-}" ] && rm -rf "$run"
  return 0
}
trap cleanup EXIT

free_port() {
  node -e '
    const s = require("net").createServer()
    s.listen(0, "127.0.0.1", () => { console.log(s.address().port); s.close() })'
}

# A Postgres or Redis given must be on this machine: the suite reaches nothing
# beyond it.
loopback='^(postgres(ql)?://([^@/]*@)?)?(127\.0\.0\.1|localhost|\[::1\])(:[0-9]+)?(/.*)?$'
for given in "${DB_POSTGRES_URL:-}" "${REDIS_HOST:-}"; do
  [ -z "$given" ] || [[ $given =~ $loopback ]] || { echo "e2e: $given is not on localhost" >&2; exit 1; }
done

# Everything a run writes (the network's repositories and blobs, Postgres and
# Redis when started here) goes in one directory, removed when it ends.
run=$(mktemp -d "$work/run.XXXXXX")
mkdir -p "$run/tmp"
export TMPDIR=$run/tmp

if [ -z "${DB_POSTGRES_URL:-}" ]; then
  need initdb "or set DB_POSTGRES_URL to a running Postgres"
  need pg_ctl "or set DB_POSTGRES_URL to a running Postgres"
  pg_port=$(free_port)
  # Postgres on macOS refuses to start without a locale in the environment.
  LC_ALL=C initdb -D "$run/pg" -U pg --auth=trust --encoding=UTF8 --locale=C >"$run/initdb.log"
  # Recorded first, so a start that fails part way is still stopped.
  started+=(postgres)
  LC_ALL=C pg_ctl -D "$run/pg" -l "$run/pg.log" -w \
    -o "-p $pg_port -c listen_addresses=127.0.0.1 -c unix_socket_directories=''" start >/dev/null
  export DB_POSTGRES_URL="postgresql://pg@127.0.0.1:$pg_port/postgres"
fi

if [ -z "${REDIS_HOST:-}" ]; then
  need redis-server "or set REDIS_HOST to a running Redis"
  need redis-cli "or set REDIS_HOST to a running Redis"
  redis_port=$(free_port)
  started+=(redis)
  redis-server --port "$redis_port" --bind 127.0.0.1 --save "" --appendonly no \
    --dir "$run" --daemonize yes --pidfile "$run/redis.pid" --logfile "$run/redis.log"
  export REDIS_HOST="127.0.0.1:$redis_port"
fi

# --- the suite ---

cd "$root"
MIX_ENV=test mix test --only e2e "$@"
