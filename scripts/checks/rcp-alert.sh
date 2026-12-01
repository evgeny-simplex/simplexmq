#!/usr/bin/env bash
set -uo pipefail

W=$PWD/rcp-alert
mkdir -p "$W"
chmod +x new/*
summary=$W/summary.txt
: > "$summary"

XRCP='/XRCP/New controller/host pairing/should reject host certificate not signed by CA of known host/'
STATIC='/Server CLIs/Static site on HTTPS port/should agree X25519 with browsers and reject a client without a supported group/'

run() {
  local name=$1 toggle=$2 pattern=$3
  local d=$W/$name
  mkdir -p "$d"
  sudo tcpdump -i any -U -s 0 -w "$d/tcp.pcap" 'tcp and not port 5432' > "$d/tcpdump.log" 2>&1 &
  sleep 2
  if env CI= $toggle PGHOST=localhost new/simplexmq-test -m "$pattern" > "$d/test.log" 2>&1; then
    echo "$name: PASS" | tee -a "$summary"
  else
    echo "$name: FAIL" | tee -a "$summary"
  fi
  sleep 1
  sudo pkill -INT tcpdump
  sleep 2
  tcpdump -r "$d/tcp.pcap" -n -tt 2> /dev/null > "$d/tcp.txt"
  echo "::group::$name"
  cat "$d/test.log"
  echo "::endgroup::"
}

for n in 1 2 3; do
  run "xrcp-head-$n" "" "$XRCP"
  run "xrcp-nodelay-$n" SMQ_TCP_NODELAY=1 "$XRCP"
done
run static-head "" "$STATIC"
run static-groups SMQ_STATIC_GROUPS=1 "$STATIC"
cat "$summary"
