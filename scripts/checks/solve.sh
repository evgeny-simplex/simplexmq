#!/usr/bin/env bash
set -uo pipefail

mkdir -p plans
status=0

solve() {
  local cabal=$1
  local name=$2
  shift 2
  echo "::group::$name: $cabal build --dry-run $*"
  if ! "$cabal" build -w ghc-9.14.1 --dry-run --builddir="plans/$name" "$@" 2>&1 | tee "plans/$name.log"; then
    echo "::error::$name: no build plan"
    status=1
  fi
  echo "::endgroup::"
}

for v in 3.14.1.1 3.16.1.0; do
  solve "cabal-$v" "cabal$v-server-postgres-tests" --enable-tests -fserver_postgres
  solve "cabal-$v" "cabal$v-client-postgres-tests" --enable-tests -fserver_postgres -fclient_postgres -fslow_servers simplexmq-test
  solve "cabal-$v" "cabal$v-standard"
  solve "cabal-$v" "cabal$v-client-library" -fclient_library
done
for v in 3.10.3.0 3.12.1.0; do
  solve "cabal-$v" "cabal$v-standard"
done

python3 scripts/checks/plans.py plans/*/cache/plan.json | tee plans/summary.txt || status=1
exit $status
