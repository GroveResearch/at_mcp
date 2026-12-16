#!/usr/bin/env bash
# Builds the Linux release inside an Ubuntu 22.04 container, so it links
# glibc 2.35 and OpenSSL 3.0.2 (rel/notices/openssl-3.0.2) and runs on
# Ubuntu 22.04, Debian 12 or later, whatever machine the job runs on. CI's
# self-hosted grove runner is Ubuntu 24.04 (glibc 2.39, OpenSSL 3.0.13), so
# building on the host would raise that floor. GitHub's ubuntu-22.04 runner,
# which built the release before, is gone for this organisation.
#
# usage: OTP_VERSION=28.5.0.10 ELIXIR_VERSION=1.19.6 \
#          scripts/build_release_in_container.sh 'mix deps.get && mix release --overwrite'
# The command runs in the repository with MIX_ENV=prod, and CI and
# RELEASE_VERSION when set (a strict build: rel/notices.exs). OTP and Elixir
# are the builds.hex.pm builds erlef/setup-beam installs on ubuntu-22.04. The
# Spaces helper is built on the host first (scripts/build_spaces_helper.sh):
# the release only copies its bundle. Everything the container writes is
# handed back to the caller's user.
set -euo pipefail
: "${OTP_VERSION:?set OTP_VERSION}" "${ELIXIR_VERSION:?set ELIXIR_VERSION}"
[ $# -eq 1 ] || { echo "usage: $0 'COMMAND'" >&2; exit 2; }
docker run --rm -v "$PWD:/src" -w /src \
  -e OTP_VERSION -e ELIXIR_VERSION -e RELEASE_VERSION -e CI -e BUILD="$1" \
  -e MIX_ENV=prod -e HOME=/tmp/home -e LANG=C.UTF-8 \
  -e OWNER="$(id -u):$(id -g)" \
  ubuntu:22.04 bash -euo pipefail -c '
    trap "chown -R \"\$OWNER\" /src" EXIT
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y -qq --no-install-recommends \
      ca-certificates curl git build-essential unzip libssl3 libncurses6 >/dev/null
    mkdir -p /opt/otp /opt/elixir
    curl -fsSL "https://builds.hex.pm/builds/otp/ubuntu-22.04/OTP-$OTP_VERSION.tar.gz" |
      tar xz -C /opt/otp --strip-components=1
    /opt/otp/Install -minimal /opt/otp >/dev/null
    curl -fsSL -o /tmp/elixir.zip "https://builds.hex.pm/builds/elixir/v$ELIXIR_VERSION-otp-${OTP_VERSION%%.*}.zip"
    unzip -q /tmp/elixir.zip -d /opt/elixir
    export PATH=/opt/otp/bin:/opt/elixir/bin:$PATH
    mkdir -p "$HOME"
    git config --global --add safe.directory /src
    mix local.hex --force >/dev/null
    mix local.rebar --force >/dev/null
    eval "$BUILD"
  '
