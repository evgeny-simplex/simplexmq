#!/bin/bash

set -uo pipefail

mode=${RUN%-*}
case "$mode" in
  full) runs=8; args=() ;;
  nosni) runs=8; args=(--skip "XFTP SNI and CORS") ;;
  sni) runs=300; args=(-m "XFTP SNI and CORS") ;;
  *) echo "unknown run: $RUN" >&2; exit 1 ;;
esac

out=segv
cores=/tmp/cores
mkdir -p "$out" "$cores"
sudo apt-get update -qq
sudo apt-get install -y -qq gdb zstd > /dev/null
sudo sysctl -w kernel.core_pattern="$cores/core.%p.%t"
ulimit -c unlimited
echo "core_pattern: $(cat /proc/sys/kernel/core_pattern)"
echo "core limit: $(ulimit -c)"
echo "nproc: $(nproc)"
uname -a
lscpu
free -m

for i in $(seq 1 "$runs"); do
  rm -f test-events.log
  start=$(date +%s)
  echo "::group::run $i of $runs ($RUN)"
  ./simplexmq-test "${args[@]}"
  code=$?
  echo "::endgroup::"
  echo "run $i of $runs ($RUN): exit $code after $(( $(date +%s) - start )) s" | tee -a "$out/runs.txt"
  if [ "$code" -gt 128 ]; then
    echo "CRASH: signal $((code - 128)) in run $i"
    cp test-events.log "$out/test-events.log"
    echo "Items started and not ended:"
    awk '$2 == "start" {s[$3] = $0} $2 == "end" {delete s[$3]} END {for (k in s) print s[k]}' test-events.log | sort
    echo "Last 40 events:"
    tail -n 40 test-events.log
    sudo dmesg | tail -n 20
    ls -la "$cores"
    core=$(ls -t "$cores"/core.* | head -n 1)
    gdb -q -batch \
      -ex 'set pagination off' \
      -ex 'set print thread-events off' \
      -ex 'p $_siginfo' \
      -ex 'info registers' \
      -ex 'info symbol $pc' \
      -ex 'info symbol $x30' \
      -ex 'x/24i $pc-48' \
      -ex 'bt 40' \
      -ex 'echo \nSTG stack (x20):\n' \
      -ex 'x/96a $x20' \
      -ex 'echo \nR1 (x22):\n' \
      -ex 'x/8a $x22' \
      -ex 'info threads' \
      -ex 'thread apply all bt 30' \
      ./simplexmq-test "$core" 2>&1 | tee "$out/gdb.txt"
    mkdir -p "$out/libs"
    ldd ./simplexmq-test | tee "$out/ldd.txt" | grep -o '/[^ ]*' | sort -u | xargs -I{} cp --parents -L {} "$out/libs/"
    zstd -T0 -q ./simplexmq-test -o "$out/simplexmq-test.zst"
    zstd -T0 -q "$core" -o "$out/core.zst"
    ls -la "$out"
    exit 1
  fi
done
echo "no crash in $runs runs"
