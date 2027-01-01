#!/usr/bin/env bats
# Who the app sees, with compose.yml's network: a listener that says the caller's address, in a container of its own (podman; named
# console-test), in the app's place. What the app does with an address is its own repository's to test (loopback_only_test.rb).
# On Linux, as the caller is this host itself:
#   bats containers/console/tests </dev/null

bats_require_minimum_version 1.5.0
HERE="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
N=console-test PORT=18080

setup_file() {
  [[ "$(uname -s)" == Linux ]] || skip "the caller is the host itself: on Linux"
  command -v podman >/dev/null || skip "no podman"
  export NET HOST IMAGE=docker.io/library/python:3.13-alpine
  NET="$(sed -n 's/^ *network_mode: "\(pasta.*\)"$/\1/p' "$HERE/compose.yml")"
  # the address this host asks others from, one of its card's
  HOST="$(ip -4 route get 192.0.2.77 | sed -n 's/.* src \([0-9.]*\).*/\1/p')"
  gone
  podman run -d --name $N --network "$NET" --cap-drop ALL -p "$HOST:$PORT:8080" "$IMAGE" python3 -c '
import http.server as h
class H(h.BaseHTTPRequestHandler):
    def do_GET(s):
        s.send_response(200); s.end_headers(); s.wfile.write(s.client_address[0].encode())
h.ThreadingHTTPServer(("0.0.0.0", 8080), H).serve_forever()' >/dev/null
  for _ in {1..50}; do inside 127.0.0.1 >/dev/null 2>&1 && return; sleep 0.2; done
  podman logs $N >&2; return 1
}
teardown_file() { gone; }
gone() { podman rm -f -t 2 $N >/dev/null 2>&1; true; }

inside() { podman exec $N wget -qO- -T 3 "http://$1:8080/"; }
# From this host, or from one of its addresses
ask() { curl -fsS -m 5 --noproxy '*' ${1:+--interface "$1"} "http://$HOST:$PORT/"; }

@test "the app's network is pasta's, with an address of its own and none of the host's" {
  [[ "$NET" == pasta:* ]]
  podman exec $N cat /proc/net/fib_trie > "$BATS_TEST_TMPDIR/fib"
  [ "$(grep -B1 'host LOCAL' "$BATS_TEST_TMPDIR/fib" | grep -oE '[0-9]+(\.[0-9]+){3}' | grep -v '^127\.' | sort -u)" = 192.0.2.2 ]
}

@test "the host itself is answered, and seen by the address it asks from, each of them" {
  [ "$(ask)" = "$HOST" ]
  local a card
  card="$(ip -4 route get 192.0.2.77 | sed -n 's/.* dev \([^ ]*\).*/\1/p')"
  for a in $(ip -4 -o addr show dev "$card" | awk '{sub("/.*", "", $4); print $4}'); do
    run ask "$a"
    echo "$a: $output"
    [ "$output" = "$a" ]
  done
}

@test "127.0.0.1 is the container's own alone: the host's is not seen as that" {
  [ "$(inside 127.0.0.1)" = 127.0.0.1 ]
  run ask 127.0.0.1
  echo "$output"
  [[ "$output" != 127.* && "$output" != "$HOST" ]]
}
