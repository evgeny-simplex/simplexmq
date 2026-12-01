#!/usr/bin/env bash
set -uo pipefail

W=$PWD/cert-purposes
mkdir -p "$W"
chmod +x new/*
summary=$W/summary.txt
: > "$summary"

M='/SMP server via TLS, memory message store/Message notifications/'
TESTS=(
  -m "${M}should create simplex connection, subscribe notifier as service and deliver notifications/"
  -m "${M}subscribe notifier as service and deliver notifications after two restarts/"
  -m "${M}should deliver pending notifications in chunks to service subscriber/"
)

run() {
  local name=$1
  shift
  if env CI= PGHOST=localhost "$@" new/simplexmq-test --fail-on=empty "${TESTS[@]}" > "$W/$name.log" 2>&1; then
    echo "$name: PASS" | tee -a "$summary"
  else
    echo "$name: FAIL" | tee -a "$summary"
  fi
  echo "::group::$name"
  cat "$W/$name.log"
  echo "::endgroup::"
}

openssl x509 -in tests/fixtures/server.crt -noout -ext extendedKeyUsage | tee "$W/server-crt-eku.txt"
run head
run client-auth-only SMQ_CLIENT_AUTH_ONLY=1
cat "$summary"
grep -qx 'head: PASS' "$summary" && grep -qx 'client-auth-only: FAIL' "$summary"
