#!/usr/bin/env bash
set -uo pipefail

mkdir -p plans
status=0

solve() {
  local name=$1
  shift
  echo "::group::$name: cabal build --dry-run $*"
  if ! cabal build --dry-run --builddir="plans/$name" "$@" 2>&1 | tee "plans/$name.log"; then
    echo "::error::$name: no build plan"
    status=1
  fi
  echo "::endgroup::"
}

solve ghc963-standard -w ghc-9.6.3 all
solve ghc963-server-postgres-tests -w ghc-9.6.3 --enable-tests -fserver_postgres all
solve ghc963-client-postgres-tests -w ghc-9.6.3 --enable-tests -fserver_postgres -fclient_postgres -fslow_servers simplexmq-test
solve ghc963-client-library -w ghc-9.6.3 -fclient_library all
grep -vx 'constraints: directory installed' cabal.project > cabal.project.ghc914
solve ghc9141-client-library -w ghc-9.14.1 --project-file=cabal.project.ghc914 -fclient_library --allow-newer=simplexmq:template-haskell all

echo "::group::ghc9141-installed-directory: cabal build --dry-run with the constraint directory installed"
cabal build --dry-run --builddir=plans/ghc9141-installed-directory -w ghc-9.14.1 -fclient_library --allow-newer=simplexmq:template-haskell all 2>&1 | tee plans/ghc9141-installed-directory.log
echo "ghc9141-installed-directory: exit ${PIPESTATUS[0]}" | tee -a plans/ghc9141-installed-directory.log
echo "::endgroup::"

python3 scripts/checks/plans.py plans/*/cache/plan.json | tee plans/summary.txt || status=1
exit $status
