#!/usr/bin/env bash
set -uo pipefail

ROOT=$PWD
W=$ROOT/interop
REL=$ROOT/rel
NEW=$ROOT/new
mkdir -p "$W/tmp"
chmod +x "$REL"/* "$NEW"/*
status=0
summary=$W/summary.txt
: > "$summary"

result() {
  echo "$1" | tee -a "$summary"
}

wait_port() {
  for _ in $(seq 1 60); do
    if ss -Hltn "sport = :$1" | grep -q .; then
      return 0
    fi
    sleep 1
  done
  echo "port $1 is not open"
  return 1
}

smp_server() {
  local name=$1 bin=$2 port=$3 web=$4
  local d=$W/$name
  mkdir -p "$d/www"
  if [ "$web" = web ]; then
    SMP_SERVER_CFG_PATH=$d/etc SMP_SERVER_LOG_PATH=$d/var "$bin" init -y --no-password --ip 127.0.0.1 --web-path "$d/www" > "$d/init.log" 2>&1
    sed -i -e "s|^https = .*|https = $port|" -e "s|^cert = .*|cert = $ROOT/tests/fixtures/web.crt|" -e "s|^key = .*|key = $ROOT/tests/fixtures/web.key|" "$d/etc/smp-server.ini"
  else
    SMP_SERVER_CFG_PATH=$d/etc SMP_SERVER_LOG_PATH=$d/var "$bin" init -y --no-password --ip 127.0.0.1 --web-path "$d/www" --disable-web > "$d/init.log" 2>&1
  fi
  sed -i "s|^port = .*|port = $port|" "$d/etc/smp-server.ini"
  SMP_SERVER_CFG_PATH=$d/etc SMP_SERVER_LOG_PATH=$d/var nohup "$bin" start > "$d/server.log" 2>&1 < /dev/null &
  wait_port "$port"
  echo "smp://$(cat "$d/etc/fingerprint")@localhost:$port" > "$d/address"
}

xftp_server() {
  local name=$1 bin=$2 port=$3
  local d=$W/$name
  mkdir -p "$d/files" "$d/www"
  XFTP_SERVER_CFG_PATH=$d/etc XFTP_SERVER_LOG_PATH=$d/var "$bin" init -p "$d/files" -q 1gb --ip 127.0.0.1 --web-path "$d/www" > "$d/init.log" 2>&1
  sed -i "s|^port = .*|port = $port|" "$d/etc/file-server.ini"
  XFTP_SERVER_CFG_PATH=$d/etc XFTP_SERVER_LOG_PATH=$d/var nohup "$bin" start > "$d/server.log" 2>&1 < /dev/null &
  wait_port "$port"
  echo "xftp://$(cat "$d/etc/fingerprint")@localhost:$port" > "$d/address"
}

xftp_transfer() {
  local name=$1 cli=$2 server=$3
  local d=$W/$name
  mkdir -p "$d/snd" "$d/rcv"
  head -c 5000000 /dev/urandom > "$d/snd/file.bin"
  "$cli" send "$d/snd/file.bin" "$d/snd" -n 1 -s "$server" --tmp="$W/tmp" > "$d/send.log" 2>&1 &&
    "$cli" recv "$d/snd/file.bin.xftp/rcv1.xftp" "$d/rcv" -y --tmp="$W/tmp" > "$d/recv.log" 2>&1 &&
    cmp "$d/snd/file.bin" "$d/rcv/file.bin"
}

sudo tcpdump -i lo -U -s 0 -w "$W/tls.pcap" 'tcp portrange 7001-7005' > "$W/tcpdump.log" 2>&1 &
sleep 3

smp_server released-smp "$REL/smp-server" 7001 noweb || status=1
smp_server new-smp "$NEW/smp-server" 7002 noweb || status=1
xftp_server released-xftp "$REL/xftp-server" 7003 || status=1
xftp_server new-xftp "$NEW/xftp-server" 7004 || status=1
smp_server new-smp-web "$NEW/smp-server" 7005 web || status=1

if INTEROP_SMP_SERVER=$(cat "$W/released-smp/address") PGHOST=localhost "$NEW/simplexmq-test" -m "/Interop/" > "$W/agents.log" 2>&1; then
  result "PASS: agents of this change exchange messages via released smp-server v7.1.0"
else
  result "FAIL: agents of this change via released smp-server v7.1.0"
  status=1
fi
tail -n 20 "$W/agents.log"

if xftp_transfer new-cli-released-xftp "$NEW/xftp" "$(cat "$W/released-xftp/address")"; then
  result "PASS: xftp CLI of this change sends and receives a 5 MB file via released xftp-server v7.1.0"
else
  result "FAIL: xftp CLI of this change via released xftp-server v7.1.0"
  status=1
fi

if xftp_transfer released-cli-new-xftp "$REL/xftp" "$(cat "$W/new-xftp/address")"; then
  result "PASS: released xftp CLI v7.1.0 sends and receives a 5 MB file via xftp-server of this change"
else
  result "FAIL: released xftp CLI v7.1.0 via xftp-server of this change"
  status=1
fi

for user in alice:5225:new-smp bob:5226:new-smp-web; do
  IFS=: read -r name ws server <<< "$user"
  mkdir -p "$W/$name/files"
  nohup "$REL/simplex-chat" -d "$W/$name/db" -p "$ws" --user-display-name "$name" -s "$(cat "$W/$server/address")" --xftp-server "$(cat "$W/new-xftp/address")" --smp-proxy never -y --files-folder "$W/$name/files" > "$W/$name/cli.log" 2>&1 < /dev/null &
done
if /usr/bin/python3 scripts/checks/chat.py 5225 5226 "$W/tmp" > "$W/chat.log" 2>&1; then
  result "PASS: released simplex-chat v7.1.5 CLIs connect, exchange messages and a 3 MB file via smp-server (alice: plain port, bob: port shared with HTTPS) and xftp-server of this change"
else
  result "FAIL: released simplex-chat v7.1.5 CLIs via servers of this change"
  status=1
fi
tail -n 30 "$W/chat.log"

sleep 2
pkill -f "$REL/simplex-chat" || true
pkill -f "$REL/smp-server" || true
pkill -f "$REL/xftp-server" || true
pkill -f "$NEW/smp-server" || true
pkill -f "$NEW/xftp-server" || true
sleep 2
sudo pkill -INT tcpdump || true
sleep 2

python3 scripts/checks/tls.py "$W/tls.pcap" \
  "7001=released smp-server v7.1.0, clients: agents of this change" \
  "7002=smp-server of this change, client: released simplex-chat v7.1.5" \
  "7003=released xftp-server v7.1.0, client: xftp CLI of this change" \
  "7004=xftp-server of this change, clients: released xftp CLI v7.1.0, simplex-chat v7.1.5" \
  "7005=smp-server of this change on a port shared with HTTPS, client: released simplex-chat v7.1.5" \
  > "$W/tls.txt" 2>&1 || status=1
cat "$W/tls.txt"
cat "$W/tls.txt" >> "$summary"
exit $status
