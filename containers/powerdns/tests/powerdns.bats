#!/usr/bin/env bats
# The server, its proxy and its copies for real, in containers of their own (podman; names with powerdns-test). On the
# machine's own architecture: run it on an amd64 and on an arm64 machine.
#   bats containers/powerdns/tests </dev/null

bats_require_minimum_version 1.5.0
HERE="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
N=powerdns-test

setup_file() {
  command -v podman >/dev/null || skip "no podman"
  # shellcheck disable=SC1091
  value() { sed -n "s/^$1=//p" "$HERE/.env.schema"; }
  export PDNS PROXY NET
  NET="$(sed -n 's/^ *network_mode: "\(pasta.*\)"$/\1/p' "$HERE/compose.yml" | sort -u)"   # compose.yml's, the same for both
  PDNS="$(value POWERDNS_IMAGE):$(value POWERDNS_TAG)" PROXY="$(value POWERDNS_PROXY_IMAGE):$(value POWERDNS_PROXY_TAG)"
  export W="$BATS_FILE_TMPDIR" EAST=east-token WEST=west-token
  openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=powerdns -addext 'subjectAltName=IP:127.0.0.1' \
    -addext 'keyUsage=critical,digitalSignature,keyCertSign' -keyout "$W/key" -out "$W/crt" 2>/dev/null
  mkdir -p "$W/certificate"; cat "$W/crt" "$W/key" > "$W/certificate/certificate.pem"
  gone
  podman volume create $N-v >/dev/null
  server; proxy
  ready
}
teardown_file() { gone; }
gone() { podman rm -f -t 2 $N-proxy $N-server $N-copies >/dev/null 2>&1; podman volume rm -f $N-v >/dev/null 2>&1; true; }

# run and state in one volume: on a Mac a socket does not pass through a directory of the host's
server() {
  podman run -d --name $N-server --network "$NET" --user 0:0 --cap-drop ALL -p 127.0.0.1:15300:5300/udp -p 127.0.0.1:15300:5300/tcp \
    -e POWERDNS_NAMESERVER=ns.example.com -v $N-v:/powerdns -v "$HERE/powerdns-pcm:/pcm/powerdns-pcm:ro" --entrypoint sh "$PDNS" \
    -c 'mkdir -p /powerdns/data /powerdns/state /powerdns/run; exec python3 -IBu /pcm/powerdns-pcm server' >/dev/null
}
proxy() {
  podman run -d --name $N-proxy --network "$NET" --user 0:0 --cap-drop ALL -p 127.0.0.1:18443:8443 \
    -e "POWERDNS_CLIENTS=${1:-east=$(sum $EAST),west=$(sum $WEST)}" -v $N-v:/powerdns -v "$HERE/proxy-pcm:/pcm/proxy-pcm:ro" \
    -v "$HERE/haproxy.cfg:/powerdns/haproxy.cfg:ro" -v "$HERE/guard.lua:/powerdns/guard.lua:ro" -v "$W/certificate:/certificate:ro" \
    --entrypoint sh "$PROXY" /pcm/proxy-pcm >/dev/null
}
sum() { printf %s "$1" | openssl dgst -sha256 -r | cut -d' ' -f1; }
ready() { local i; for i in $(seq 60); do [ "$(ask "$EAST" GET)" != 200 ] || return 0; sleep 0.5; done; podman logs $N-server; podman logs $N-proxy; false; }
# ask <token> <method> [<zone>] [<body>] [curl's]: the status; the body in $W/said
ask() {
  local t="$1" m="$2" z="${3:-}" b="${4:-}"; shift $(( $# > 4 ? 4 : $# ))
  curl -s -o "$W/said" -w '%{http_code}' --cacert "$W/crt" --path-as-is -X "$m" -H "X-API-Key: $t" ${b:+-H "Content-Type: application/json" --data-raw "$b"} "$@" \
    "https://127.0.0.1:18443/api/v1/servers/localhost/zones${z:+/$z}"
}
is() { local want="$1"; shift; local got; got="$("$@")"; echo "$*: $got, for $want: $(cat "$W/said" 2>/dev/null)"; [ "$got" = "$want" ]; }
zone() { printf '{"name": "%s", "kind": "Native", "account": "%s", "nameservers": ["ns.example.com."], "soa_edit_api": "INCREASE"}' "$1" "$2"; }
put() { printf '{"rrsets": [{"name": "%s", "type": "A", "ttl": 300, "changetype": "REPLACE", "records": [{"content": "%s", "disabled": false}]}]}' "$1" "$2"; }
name() { dig +time=2 +tries=1 "$@" @127.0.0.1 -p 15300 +short; }
code() { dig +time=2 +tries=1 "$@" @127.0.0.1 -p 15300 | grep -oE 'status: [A-Z]+'; }

@test "a client makes a zone and its records, and they are answered at once, by UDP and TCP" {
  is 201 ask $EAST POST "" "$(zone acme.example.com. east/acme)"
  is 204 ask $EAST PATCH acme.example.com. "$(put www.acme.example.com. 192.0.2.1)"
  [ "$(name www.acme.example.com)" = 192.0.2.1 ]
  [ "$(name www.acme.example.com +tcp)" = 192.0.2.1 ]
  [ "$(code nope.acme.example.com)" = "status: NXDOMAIN" ]
  [ "$(code example.org)" = "status: REFUSED" ]
  [[ "$(name acme.example.com SOA)" == "ns.example.com. hostmaster.acme.example.com. "*" 60" ]]
  is 204 ask $EAST PATCH acme.example.com. "$(put www.acme.example.com. 192.0.2.2)"
  [ "$(name www.acme.example.com)" = 192.0.2.2 ]
  is 409 ask $EAST POST "" "$(zone acme.example.com. east/acme)"
  # a long change, larger than the proxy holds at once
  local long; long="$(printf '{"content": "\\"%0200d\\"", "disabled": false},' $(seq 150))"
  is 204 ask $EAST PATCH acme.example.com. "{\"rrsets\": [{\"name\": \"t.acme.example.com.\", \"type\": \"TXT\", \"ttl\": 300, \"changetype\": \"REPLACE\", \"records\": [${long%,}]}]}"
}

@test "a zone is answered as soon as it is made, and gone as soon as it is not, also for who asked before" {
  # one of its own, and one in another of the same client's. Nothing is put in them after: a change of records is another way
  local z
  is 201 ask $EAST POST "" "$(zone soon.example.com. east/acme)"
  for z in late.example.com in.soon.example.com; do
    [ "$(code $z SOA)" != "status: NOERROR" ]; [ "$(code www.$z)" != "status: NOERROR" ]; [ "$(name $z NS)" = "" ]
    is 201 ask $EAST POST "" "$(zone $z. east/acme)"
    [[ "$(name $z SOA)" == "ns.example.com. hostmaster.$z. "* ]]
    [ "$(name $z NS)" = ns.example.com. ]
    dig +time=2 +tries=1 www.$z @127.0.0.1 -p 15300 | grep -q "^$z\..*SOA"
    is 204 ask $EAST DELETE $z.
    [ "$(name $z SOA)" = "" ]; [ "$(name $z NS)" = "" ]
  done
  [ "$(code in.soon.example.com SOA)" = "status: NXDOMAIN" ]
  is 204 ask $EAST DELETE soon.example.com.
}

@test "neither has an address of the host's: a question from the host itself is not taken for the container's own" {
  [ "$(grep -c "network_mode: \"$NET\"" "$HERE/compose.yml")" = 2 ]
  local c
  for c in server proxy; do
    podman exec $N-$c cat /proc/net/fib_trie > "$W/fib"
    [ "$(grep -B1 'host LOCAL' "$W/fib" | grep -oE '[0-9]+(\.[0-9]+){3}' | grep -v '^127\.' | sort -u)" = 192.0.2.2 ]
  done
}

@test "without a client's token, or for anything but the zones, nothing is answered" {
  is 401 ask "" GET
  is 401 ask nobody GET
  is 401 ask "$(sum $EAST)" GET
  is 401 ask "$EAST,$WEST" GET
  local c
  for c in ../../localhost ../config ../cache/flush acme.example.com./metadata acme.example.com./cryptokeys acme.example.com./export acme.example.com./notify 'acme.example.com.?rrsets=false' acme=2Eexample.com.; do
    is 403 ask $EAST GET "$c"
  done
  for c in PUT POST OPTIONS; do is 403 ask $EAST $c acme.example.com. '{"account": "west/x"}'; done
  is 403 ask $EAST DELETE
}

@test "a client changes the zones of its own account alone" {
  is 201 ask $WEST POST "" "$(zone beta.example.com. west/beta)"
  is 403 ask $WEST PATCH acme.example.com. "$(put www.acme.example.com. 192.0.2.66)"
  is 403 ask $WEST DELETE acme.example.com.
  is 404 ask $WEST DELETE none.example.com.
  is 403 ask $EAST DELETE beta.example.com.
  [ "$(name www.acme.example.com)" = 192.0.2.2 ]
  # who has a name is no secret between the sites' operators: each has to see it, to refuse it
  is 200 ask $WEST GET acme.example.com.
  is 403 ask $EAST POST "" "$(zone gamma.example.com. west/gamma)"
  # a client's name is the whole of the account's first word
  is 403 ask $EAST POST "" "$(zone gamma.example.com. eastern/gamma)"
  is 403 ask $EAST POST "" "$(zone gamma.example.com. "")"
  is 403 ask $EAST POST "" "$(zone gamma.example.com. east)"
}

@test "a zone in another's, or around it, is not made; nor is one whose request can be read in two ways" {
  is 403 ask $WEST POST "" "$(zone www.acme.example.com. west/beta)"
  is 403 ask $WEST POST "" "$(zone example.com. west/beta)"
  is 403 ask $WEST POST "" "$(zone com. west/beta)"
  is 201 ask $EAST POST "" "$(zone notacme.example.com. east/x)"
  local z='"name": "d.example.com.", "kind": "Native"'
  is 403 ask $WEST POST "" "{$z, \"account\": \"west/b\", \"account\": \"east/acme\"}"
  is 403 ask $WEST POST "" "{$z, \"account\": \"west/b\", \"\\u0061ccount\": \"east/acme\"}"
  is 403 ask $WEST POST "" "{$z, \"account\": \"west/b\", \"rrsets\": []}"
  is 403 ask $WEST POST "" "{$z, \"account\": \"west/b\", \"id\": \"acme.example.com.\"}"
  is 403 ask $WEST POST "" "{\"name\": \"www.Acme.example.com.\", \"kind\": \"Native\", \"account\": \"west/b\"}"
  is 403 ask $WEST POST "" "{$z, \"account\": \"west/b\"}" --http1.1 -H "Transfer-Encoding: chunked"
  is 403 ask $WEST POST "" "{$z, \"account\": \"west/b\", \"x\": \"$(printf '%020000d' 0)\"}"
  is 404 ask $WEST GET d.example.com.
}

@test "the key and the settings are the account's own; no secret is in a log" {
  local key; key="$(podman exec $N-server cat /powerdns/state/api-key)"
  [ "${#key}" = 64 ]
  [ "$(podman exec $N-server stat -c %a /powerdns/state/api-key /powerdns/run/pdns.conf /powerdns/data/pdns.sqlite3 | sort -u)" = 600 ]
  is 401 ask "$key" GET
  ! { podman logs $N-server; podman logs $N-proxy; } 2>&1 | grep -F -e "$key" -e $EAST -e $WEST
}

@test "a copy when the zones have changed and not otherwise; it is whole, and zones come back from it" {
  p() { podman run --rm --network none --user 0:0 --cap-drop ALL -v $N-v:/powerdns -v "$HERE/powerdns-pcm:/pcm/powerdns-pcm:ro" --entrypoint sh "$PDNS" -c "mkdir -p /powerdns/copies; $1"; }
  run p 'python3 -IB /pcm/powerdns-pcm copy; python3 -IB /pcm/powerdns-pcm copy; ls /powerdns/copies | wc -l; python3 -IB /pcm/powerdns-pcm check; stat -c %a /powerdns/copies/*'
  echo "$output"
  [ "$status" -eq 0 ] && grep -qx 1 <<< "$output" && grep -qE 'whole, 3 zones, [0-9]+ records' <<< "$output" && grep -qx 600 <<< "$output"
  is 204 ask $EAST DELETE acme.example.com.
  [ "$(code www.acme.example.com)" = "status: REFUSED" ]
  sleep 1
  run p 'POWERDNS_COPIES_KEEP=2 python3 -B /pcm/powerdns-pcm copy; ls /powerdns/copies | wc -l'; grep -qx 2 <<< "$output"
  podman stop -t 5 $N-server >/dev/null
  p 'cp /powerdns/copies/$(ls /powerdns/copies | head -1) /powerdns/data/pdns.sqlite3; rm -f /powerdns/data/pdns.sqlite3-*'
  is 503 ask $EAST GET
  is 503 ask $EAST DELETE notacme.example.com.
  is 503 ask $EAST POST "" "$(zone e.example.com. east/x)"
  podman start $N-server >/dev/null; ready
  [ "$(name www.acme.example.com)" = 192.0.2.2 ]
  run p 'echo no > /powerdns/copies/powerdns-99990101T000000Z.sqlite3; python3 -IB /pcm/powerdns-pcm check'; [ "$status" -ne 0 ]
}

@test "the server killed comes back with its zones; a client taken off the list is refused; a list that is wrong stops the proxy" {
  # each program killed is back by itself, its container the same one; and the container killed, started
  local c
  for c in "server python3 -c 'import os; [os.kill(int(p), 9) for p in os.listdir(\"/proc\") if p.isdigit() and open(f\"/proc/{p}/comm\").read() == \"pdns_server\\n\"]'" "proxy pkill -9 haproxy"; do
    podman exec $N-${c%% *} sh -c "${c#* }"; sleep 0.5; ready
    [ "$(podman inspect -f '{{.RestartCount}}' $N-${c%% *})" = 0 ]
    [[ "$(podman logs $N-${c%% *} 2>&1)" == *"started again"* ]]
  done
  [ "$(name www.acme.example.com)" = 192.0.2.2 ]
  local t; t=$SECONDS; podman stop -t 9 $N-server >/dev/null; [ $((SECONDS - t)) -lt 7 ]
  podman start $N-server >/dev/null; ready
  [ "$(name www.acme.example.com)" = 192.0.2.2 ]
  podman rm -f -t 2 $N-proxy >/dev/null; proxy "east=$(sum $EAST)"; ready
  is 401 ask $WEST GET
  podman rm -f -t 2 $N-proxy >/dev/null; proxy "east=$EAST"; sleep 2
  [ "$(podman inspect -f '{{.State.Running}}' $N-proxy)" = false ]
  run podman logs $N-proxy; [[ "$output" == *"east has no sha256"* && "$output" != *"$EAST"* ]]
}
