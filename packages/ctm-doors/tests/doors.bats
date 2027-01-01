#!/usr/bin/env bats
# A door from end to end: this package's socket, the real ssh and sshd (one of the test's own, as this user, on 127.0.0.1),
# ctm's door.py join as the key's forced command, and a stand-in for the door. And what that key cannot do.
#
# On Linux, with bats, sshd, socat, python3 and curl; anfs's library is ANFS_TEST_LIB, else the installed one:
#   bats packages/ctm-doors/tests

bats_require_minimum_version 1.5.0

setup_file() {
  [[ "$OSTYPE" == linux* ]] || skip "Linux only"
  local c
  for c in socat ssh python3 curl; do command -v "$c" >/dev/null || skip "no $c"; done
  [[ -x /usr/sbin/sshd ]] || skip "no sshd"
}

setup() {
  PKG="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  T="$(mktemp -d /tmp/doors.XXXXXX)"
  export HOME="$T/home" XDG_RUNTIME_DIR="$T/run"
  unset XDG_CONFIG_HOME XDG_STATE_HOME XDG_DATA_HOME XDG_CACHE_HOME SSH_AUTH_SOCK
  mkdir -p "$HOME" "$T/run/anfs/sockets" && chmod 700 "$T" "$HOME" "$T/run"
  PIDS=()
  PORT=$(( 20000 + RANDOM % 20000 ))
  ssh-keygen -q -t ed25519 -N '' -f "$T/host"
  ssh-keygen -q -t ed25519 -N '' -f "$T/key"
  printf 'restrict,from="127.0.0.1",command="XDG_RUNTIME_DIR=%s python3 -IB %s join" %s\n' "$T/run" \
    "$PKG/../cloud-tenant-manager/home/.local/lib/anfs/tools/ctm/sh/door.py" "$(cat "$T/key.pub")" > "$T/authorized"
  printf 'Port %s\nListenAddress 127.0.0.1\nHostKey %s\nAuthorizedKeysFile %s\nPidFile none\nUsePAM no\nStrictModes no\nSubsystem sftp internal-sftp\nPasswordAuthentication no\nKbdInteractiveAuthentication no\n' \
    "$PORT" "$T/host" "$T/authorized" > "$T/sshd"
  /usr/sbin/sshd -D -e -f "$T/sshd" 2> "$T/sshd.log" 3>&- & PIDS+=($!)
  printf '[127.0.0.1]:%s %s\n' "$PORT" "$(cut -d' ' -f1,2 "$T/host.pub")" > "$T/known"
  printf 'Host door\n  HostName 127.0.0.1\n  Port %s\n  IdentityFile %s\n  UserKnownHostsFile %s\n' "$PORT" "$T/key" "$T/known" > "$T/one.conf"
  # ctm's door: it says each line again. And a socket beside it that is nobody's business
  socat -t 30 "UNIX-LISTEN:$T/run/anfs/sockets/ctm.sock,fork" 'SYSTEM:sed -u s/^/door\:/' 3>&- & PIDS+=($!)
  socat "UNIX-LISTEN:$T/other.sock,fork" 'SYSTEM:echo OTHER' 3>&- & PIDS+=($!)
  "$PKG/home/.local/lib/anfs/tools/ctm-doors/door" listen "$T/one.conf" "$T/doors/one.sock" 3>&- & PIDS+=($!)
  for _ in {1..50}; do [[ ! -S "$T/doors/one.sock" || ! -S "$T/other.sock" ]] || break; sleep 0.1; done
  for _ in {1..50}; do (: < "/dev/tcp/127.0.0.1/$PORT") 2>/dev/null && break; sleep 0.1; done
}

teardown() {
  [[ -n "${T:-}" ]] || return 0
  for m in {0..5}; do ssh -F "$T/one.conf" -o ControlPath="$T/run/ctm-doors/%C.$m" -O exit door 2>/dev/null || true; done
  kill "${PIDS[@]}" 2>/dev/null || true
  rm -rf "$T"
}

say() { socat -t 10 - "UNIX:$T/doors/one.sock"; }
# With the key, as somebody who has it would: nothing of this package's
with_key() { timeout 10 ssh -F "$T/one.conf" -o BatchMode=yes -o LogLevel=ERROR "$@" </dev/null; }

@test "a connection to the socket is one to the door" {
  [ "$(say <<< hello)" = door:hello ]
  [ "$(stat -c %a "$T/doors/one.sock")" = 600 ]
}

@test "40 at once with no ssh connection there yet: each is answered, over five" {
  local i
  for i in {1..40}; do { (echo "$i"; sleep 8) | say >> "$T/said.$i"; } 3>&- & done
  for _ in {1..70}; do [ "$(cat "$T"/said.* | grep -c '^door:')" -lt 40 ] || break; sleep 0.1; done
  [ "$(cat "$T"/said.* | sort -u | grep -c '^door:')" -eq 40 ]
  [ "$(grep -c 'Accepted publickey' "$T/sshd.log")" -eq 5 ]
}

@test "the connection cut: the next makes its own" {
  [ "$(say <<< a)" = door:a ]
  ssh -F "$T/one.conf" -o ControlPath="$T/run/ctm-doors/%C.0" -O exit door
  [ "$(say <<< b)" = door:b ]
}

@test "the key runs no command, no shell, no file transfer" {
  run with_key door "echo RAN"
  [[ "$output" != *RAN* ]]
  run with_key -tt door
  [[ "$output" == *"PTY allocation request failed"* ]]
  # what it types goes to the door and to no shell
  run bash -c 'echo "echo \$((6*7))" | timeout 10 ssh -T -F "$1" -o BatchMode=yes door' _ "$T/one.conf"
  [ "$output" = 'door:echo $((6*7))' ]
  run with_key -s door sftp
  [ -z "$output" ]
  run timeout 10 scp -F "$T/one.conf" -o BatchMode=yes door:/etc/passwd "$T/stolen"
  [ ! -s "$T/stolen" ]
}

@test "the key forwards nothing: no other socket, no port, either way" {
  socat "TCP-LISTEN:$((PORT + 1)),bind=127.0.0.1,fork,reuseaddr" 'SYSTEM:echo PORT' 3>&- & PIDS+=($!)
  sleep 0.5
  [ "$(socat -u "UNIX:$T/other.sock" -)" = OTHER ]
  [ "$(socat -u "TCP:127.0.0.1:$((PORT + 1))" -)" = PORT ]
  with_key -N -L "$T/l.sock:$T/other.sock" -L "$((PORT + 2)):127.0.0.1:$((PORT + 1))" -D "$((PORT + 3))" door 3>&- & PIDS+=($!)
  sleep 2
  run socat -u "UNIX:$T/l.sock" -
  [[ "$output" != *OTHER* ]]
  run socat -u "TCP:127.0.0.1:$((PORT + 2))" -
  [[ "$output" != *PORT* ]]
  run curl -s --max-time 2 --socks5 "127.0.0.1:$((PORT + 3))" "http://127.0.0.1:$((PORT + 1))"
  [ "$status" -ne 0 ]
  run with_key -o ExitOnForwardFailure=yes -R "$T/r.sock:127.0.0.1:$PORT" door
  [ "$status" -ne 0 ]
  [ ! -e "$T/r.sock" ]
  run with_key -o ExitOnForwardFailure=yes -R "$((PORT + 4)):127.0.0.1:$PORT" door
  [ "$status" -ne 0 ]
  run with_key -W "127.0.0.1:$((PORT + 1))" door
  [[ "$output" != *PORT* ]]
}

@test "install: a service for each conf; one that is gone goes; remove takes them all" {
  local lib="${ANFS_TEST_LIB:-$HOME/.local/lib/anfs}" units="$HOME/.config/systemd/user" conf="$HOME/.config/anfs/tools/ctm-doors"
  [[ -f "$lib/service.sh" ]] || skip "no anfs library (ANFS_TEST_LIB)"
  # packages in a root of their own, as anfs setup has them: nothing of theirs is in the home
  export ANFS_PACKAGE_ROOT="$T/root"
  mkdir -p "$T/bin" "$conf" "$T/root/.local/lib/anfs/tools"
  ln -s "$PKG/home/.local/lib/anfs/tools/ctm-doors" "$T/root/.local/lib/anfs/tools/ctm-doors"
  printf '#!/bin/sh\necho "$*" >> "%s/systemctl"\n' "$T" > "$T/bin/systemctl"
  printf '#!/bin/sh\necho yes\n' > "$T/bin/loginctl"
  chmod +x "$T/bin/"*
  hook() {
    PATH="$T/bin:$PATH" _ANFS_LIB_DIR="$lib" bash -c 'set -eu; user_message() { echo "$*"; }; ppm_fail() { echo "FAIL $*"; }
      _anfs_svc_home_ok() { :; }; . "$1"; eval "$(declare -f _ctm_doors_pkg | sed "s/^}/anfs_unit_home_ok() { :; }; }/")"; "$2"' _ "$PKG/install.sh" "$1"
  }
  run hook post_install
  [[ "$output" == *"no door yet"* ]]
  touch "$conf/one.conf" "$conf/two.conf"
  run hook post_install
  echo "$output"
  [ "$status" -eq 0 ]
  grep -q "^ExecStart=$T/root/.local/lib/anfs/tools/ctm-doors/door listen $conf/one.conf $HOME/.local/state/anfs/tools/ctm-doors/doors/one.sock$" "$units/ctm-doors-one.service"
  grep -q 'restart ctm-doors-two.service' "$T/systemctl"
  rm "$conf/two.conf"
  run hook post_install
  [ ! -e "$units/ctm-doors-two.service" ]
  [ -e "$units/ctm-doors-one.service" ]
  run hook post_remove
  [ ! -e "$units/ctm-doors-one.service" ]
  [ -e "$conf/one.conf" ]
}
