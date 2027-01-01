#!/usr/bin/env bats
# ctm over the toolkit API: anfs rpc itself, and ctm's own door in front of it. The real anfs (the
# mounted core's), its ppm a stand-in; the cluster is helper.bash's.

bats_require_minimum_version 1.5.0
load helper
setup() { ctm_setup; rpc_setup; }
teardown() {
  [[ -z "${DOOR_PID:-}" ]] || kill "$DOOR_PID" 2>/dev/null || true
  ctm_teardown
}

SOCK() { printf '%s/run/anfs/sockets/ctm.sock' "$T"; }

# The door, open. What reaches anfs is in asked: a line per request
door() {
  mkdir -p "$T/front"
  printf '#!/usr/bin/env bash\nIFS= read -r l; printf "%%s %%s\\n" "$*" "$l" >> "%s/asked"\nexec "%s" "$@" <<< "$l"\n' "$T" "$HOME/.local/bin/anfs" > "$T/front/anfs"
  chmod +x "$T/front/anfs"
  : > "$T/asked"
  PATH="$T/front:$PATH" "$CTM" __door > "$T/door.log" 2>&1 3>&- &
  DOOR_PID=$!
  until_ok python3 -IB "$PKG/home/.local/lib/anfs/tools/ctm/sh/door.py" ask "$(SOCK)"
}

# Lines sent on one connection, the answers in output. Usage: say <line>...
say() {
  run python3 - "$(SOCK)" "$@" <<'P'
import socket, sys
s = socket.socket(socket.AF_UNIX); s.settimeout(90); s.connect(sys.argv[1])
s.sendall("".join(a + "\n" for a in sys.argv[2:]).encode("utf-8", "surrogateescape")); s.shutdown(socket.SHUT_WR)
while b := s.recv(65536):
    sys.stdout.write(b.decode())
P
  echo "$output"
}
# Usage: call <method> [<params, JSON>] [<id>]
call() { say "{\"jsonrpc\":\"2.0\",\"id\":${3:-7},\"method\":\"$1\",\"params\":${2:-{\}}}"; }
# The field at fault and its code: in the error's data, or in its message (anfs 0.52.0's)
fault() { jl '(.error.data | select(has("field")) | .field + " " + .code) // (.error.message | from_json | .field + " " + .code)'; }
code() { yq -p=json -oy '.error.code' <<< "${lines[${1:-0}]}"; }

@test "rpc: ctm's commands are methods, their results typed" {
  tenant acme 1
  rpc ctm.tenant.list '{}' read
  [ "$(jl '.result[0].tenant')" = lab/acme ]
  rpc ctm.instance.list '{"tenant": "acme"}' read
  [ "$(jl '.result[0] | .name + " " + .status + " " + (.cores | tag)')" = "web1 pending !!int" ]
  rpc ctm.instance.show '{"tenant": "acme", "name": "web1"}' read
  [ "$(jl .result.image)" = debian-13 ]
  rpc ctm.image.list '{"site": "lab"}' read
  [ "$(jl '.result[1].latest')" = debian-13 ]
  rpc ctm.instance.create '{"tenant": "acme", "name": "web2", "image": "debian-13", "cores": 9, "memory": "512M", "disk": "10G", "tenant_keys": true}'
  [ "$(fault)" = "cores invalid" ]
  rpc ctm.instance.create '{"tenant": "acme", "name": "web2", "image": "debian-13", "cores": 1, "memory": "512M", "disk": "10G", "tenant_keys": true}' read
  [ "$(jl .error.code)" = -32002 ]
  rpc ctm.instance.create '{"tenant": "acme", "name": "web2", "image": "debian-13", "cores": 1, "memory": "512M", "disk": "10G", "tenant_keys": true}'
  [ "$(jl '.result[] | select(has("result")) | .result.name')" = web2 ]
  rpc ctm.tenant.plan '{"tenant": "acme"}'
  id="$(jl '.result[] | select(has("result")) | .result.plan')"
  [[ "$id" =~ ^[0-9a-f]{32}$ ]]
  rpc ctm.tenant.apply "{\"tenant\": \"acme\", \"plan\": \"$id\"}"
  [ "$(jl .error.code)" = 77 ]
  rpc ctm.tenant.apply "{\"tenant\": \"acme\", \"plan\": \"$id\", \"yes\": true}"
  [ "$(jl '.result[] | select(has("summary")) | .summary')" = "lab/acme at lab: applied" ]
  rpc ctm.tenant.apply "{\"tenant\": \"acme\", \"plan\": \"$id\", \"yes\": true}"
  [ "$(jl .error.code) $(fault)" = "75 plan stale" ]
  rpc ctm.tenant.destroy '{"tenant": "acme", "yes": true}'
  [ "$(jl .error.code)" = 77 ]
}

@test "door: the socket is its user's alone, a stale one is replaced, a second door refused" {
  mkdir -p "$T/run/anfs/sockets"; chmod 755 "$T/run/anfs/sockets"
  python3 -c 'import socket, sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$(SOCK)"
  door
  [ "$(stat -c '%a %F' "$(SOCK)")" = "600 socket" ]
  [ "$(stat -c %a "$T/run/anfs/sockets")" = 700 ]
  run "$CTM" __door
  [ "$status" -eq 1 ]
  [[ "$output" == *"a door is open already"* ]]
}

@test "door: the trial's methods and no other; what is refused runs nothing" {
  tenant acme 1
  door
  local m n=0
  for m in ctm.tenant.destroy ctm.tenant.validate ctm.config.set ctm.config.list ctm.instance.destroy ctm.door.down \
    ctm.door.status ppm.package.list ppm.package.install pcm.container.exec anfs.call.create anfs.call.show anfs.rpc \
    ctm.tenant ctm.list ctm.__door "ctm.tenant.list " CTM.tenant.list ctm.tenant.list.x "ctm.tenant.list\\nctm.tenant.destroy" ""; do
    call "$m" '{"tenant": "acme", "yes": true}'
    [ "$(code)" = -32002 ]
  done
  [ ! -s "$T/asked" ]
  call ctm.tenant.list
  [ "$(jl '.result[0].tenant')" = lab/acme ]
  [ "$(jl .id)" = 7 ]
  call ctm.tenant.list '{}' '"a-b"'
  [ "$(jl .id)" = a-b ]
  # a read runs under the read grant
  run ! grep -v '^rpc --grant read ' "$T/asked"
  grep -q 'ctm.tenant.list' "$T/asked"
}

@test "door: a request cannot carry a second one, or more than its method takes" {
  tenant acme 1
  door
  say '{"jsonrpc":"2.0","id":1,"method":"ctm.tenant.list","method":"ctm.tenant.destroy"}'; [ "$(code)" = -32700 ]
  say '{"jsonrpc":"2.0","id":1,"method":"ctm.tenant.list","params":{},"params":{"yes":true}}'; [ "$(code)" = -32700 ]
  say '[{"jsonrpc":"2.0","id":1,"method":"ctm.tenant.list"}]'; [ "$(code)" = -32600 ]
  say '{"jsonrpc":"2.0","id":1,"method":"ctm.tenant.list","token":"x"}'; [ "$(code)" = -32600 ]
  say '{"jsonrpc":"2.0","id":{"a":1},"method":"ctm.tenant.list"}'; [ "$(code)" = -32600 ]
  say '{"jsonrpc":"2.0","id":1,"method":["ctm.tenant.list"]}'; [ "$(code)" = -32002 ]
  say '{"jsonrpc":"2.0","id":1,"method":"ctm.tenant.list","params":[]}'; [ "$(code)" = -32602 ]
  call ctm.tenant.show '{"tenant":"acme\u0000--site=x"}'; [ "$(code)" = -32602 ]
  call ctm.tenant.show '{"tenant":"acme\n{\"method\":\"ctm.tenant.destroy\"}"}'; [ "$(code)" = -32602 ]
  call ctm.tenant.show '{"tenant":"\ud800"}'; [ "$(code)" = -32602 ]
  call ctm.tenant.show '{"tenant":1e999}'; [ "$(code)" = -32603 ]
  call ctm.tenant.show '{"tenant":{"a":1}}'; [ "$(code)" = -32602 ]
  call ctm.tenant.show '{"--tenant":"acme"}'; [ "$(code)" = -32602 ]
  call rpc.discover '{"x":1}'; [ "$(code)" = -32602 ]
  say "$(printf '%070000d' 1)"; [ "$(code)" = -32600 ]
  # no id: it asks no answer, so it is not run
  say '{"jsonrpc":"2.0","method":"ctm.tenant.list"}'; [ -z "$output" ]
  [ ! -s "$T/asked" ]
  # these get to anfs, which knows what the method takes
  local p
  for p in '"config":"x"' '"ANFS_CTM_TENANTS_DIR":"/tmp"' '"anfs_ctm_tenants_dir":"/tmp"' '"debug":true' '"trace":true' '"passthrough":["-n"]' '"json":true'; do
    call ctm.tenant.show "{\"tenant\":\"acme\",$p}"; [ "$(code)" = -32602 ]
  done
  # an argument that looks like an option is an argument
  call ctm.tenant.show '{"tenant":"--trace"}'
  [ "$(code)" = 1 ]
  [ "$(jl '.error.data.command | join(" ")')" = "ctm show -- --trace" ]
  call ctm.tenant.show '{"tenant":"nope"}'
  [ "$(fault)" = "tenant unknown" ]
}

@test "door: a new tenant's key is text; a file of the host's is not read" {
  door
  echo "ssh-ed25519 AAAAFILE host" > "$T/id.pub"
  call ctm.tenant.create "{\"tenant\":\"lab/acme\",\"site\":\"lab\",\"ssh_key\":\"$T/id.pub\"}"
  [ "$(code)" = -32602 ]
  [ ! -s "$T/asked" ]
  # nor by the text's own name
  call ctm.tenant.create "{\"tenant\":\"lab/acme\",\"site\":\"lab\",\"ssh_public_key\":\"$T/id.pub\"}"
  [ "$(fault)" = "ssh_public_key invalid" ]
  [ ! -e "$ANFS_CTM_TENANTS_DIR/lab/acme" ]
  # a private one on one line gets no further than the door: anfs logs what it runs
  call ctm.tenant.create "{\"tenant\":\"lab/acme\",\"site\":\"lab\",\"ssh_public_key\":\"-----BEGIN OPENSSH PRIVATE KEY----- $SECRET\"}"
  [ "$(fault)" = "ssh_public_key invalid" ]
  [[ "$output" != *"$SECRET"* ]]
  [ ! -s "$T/asked" ]
  call ctm.tenant.create '{"tenant":"lab/acme","site":"lab","ssh_public_key":"ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHRleHR0ZXh0dGV4dHRleHR0ZXh0dGV4dHRleHR0ZXh0 app"}'
  [ "$(yq '.ssh_keys[0]' "$ANFS_CTM_TENANTS_DIR/lab/acme/tenant.yml")" = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHRleHR0ZXh0dGV4dHRleHR0ZXh0dGV4dHRleHR0ZXh0 app" ]
  call rpc.discover
  [ "$(jl '.result.methods[] | select(.name == "ctm.tenant.create") | .params | map(.name) | (contains(["ssh_public_key"]) | tostring) + " " + (any_c(. == "ssh_key") | tostring)')" = "true false" ]
}

@test "door: an apply is of a plan, by its id; without one nothing runs" {
  tenant acme 1
  door
  local p
  for p in '' ',"plan":""' ',"plan":null'; do
    call ctm.tenant.apply "{\"tenant\":\"acme\",\"yes\":true$p}"
    [ "$(code)" = -32602 ]
    [ "$(fault)" = "plan required" ]
  done
  [ ! -s "$T/asked" ]
  [ ! -s "$FAKE_TOFU_LOG" ]
}

@test "door: an instance down, up, restarted and removed; what cannot be has its code" {
  tenant acme 1
  local F="$ANFS_CTM_TENANTS_DIR/lab/acme/lab.yml"
  door
  call ctm.instance.down '{"tenant":"acme","name":"web1"}'
  [ "$(fault)" = "name pending" ]
  "$CTM" -q apply acme -y
  call ctm.instance.down '{"tenant":"acme","name":"web1"}'
  [ "$(jl '.result[] | select(has("result")) | .result | .status + " " + .state + " " + (.acted | tag)')" = "stopped stopped !!bool" ]
  call ctm.instance.restart '{"tenant":"acme","name":"web1"}'
  [ "$(fault)" = "name stopped" ]
  call ctm.instance.up '{"tenant":"acme","name":"web1","streaming":true}'
  [ "$(tail -n 1 <<< "$output" | yq -p=json .result.exit)" = 0 ]
  call ctm.instance.restart '{"tenant":"acme","name":"web1"}'
  [ "$(jl '.result[] | select(has("result")) | .result.status')" = running ]
  pve_set '.vms["4300101"].deaf = true'
  call ctm.instance.down '{"tenant":"acme","name":"web1"}'
  [ "$(fault)" = "name unresponsive" ]
  # a value is of its type
  call ctm.instance.down '{"tenant":"acme","name":"web1","force":"yes"}'
  [ "$(code)" = -32602 ]
  [ "$(pve '.vms["4300101"].status')" = running ]
  call ctm.instance.down '{"tenant":"acme","name":"web1","force":true}'
  [ "$(pve '.vms["4300101"].status')" = stopped ]
  call ctm.instance.remove '{"tenant":"acme","name":"web1"}'
  [ "$(jl '.result[] | select(has("result")) | .result | .name + " " + .state + " " + (.made | tostring)')" = "web1 removed true" ]
  [ "$(cat "$F")" = "instances: {}" ]
  call ctm.instance.list '{"tenant":"acme"}'
  [ "$(jl '.result[0] | .name + " " + .status + " " + .state')" = "web1 stopped removed" ]
}

@test "door: a tenant's quota and keys, their values typed" {
  tenant acme 1
  local F="$ANFS_CTM_TENANTS_DIR/lab/acme/tenant.yml" k="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFRXT1RXT1RXT1RXT1RXT1RXT1RXT1RXT1RXT1RXT1RX app"
  door
  call ctm.tenant.update "{\"tenant\":\"acme\",\"ssh_public_key\":[\"$k\",\"-----BEGIN OPENSSH PRIVATE KEY----- $SECRET\"]}"
  [ "$(fault)" = "ssh_public_key invalid" ]
  [[ "$output" != *"$SECRET"* ]]
  [ ! -s "$T/asked" ]
  call ctm.tenant.update "{\"tenant\":\"acme\",\"cores\":4,\"memory\":\"2G\",\"ssh_public_key\":[\"$k\",\"ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIE9ORU9ORU9ORU9ORU9ORU9ORU9ORU9ORU9ORU9ORU9O op\"]}"
  [ "$(jl '.result[] | select(has("result")) | .result | (.cores | tostring) + " " + .memory + " " + (.ssh_keys | tostring) + " " + (.apply | tostring)')" = "4 2G 2 false" ]
  [ "$(yq -o=json -I=0 '[.quota.cores, .ssh_keys[0]]' "$F")" = "[4,\"$k\"]" ]
  call ctm.tenant.update '{"tenant":"acme","site":"lab","memory":"256M"}'
  [ "$(fault)" = "memory invalid" ]
  [[ "$output" == *"over the quota at lab"* ]]
  call ctm.tenant.update "{\"tenant\":\"acme\",\"no_keys\":true,\"ssh_public_key\":[\"$k\"]}"
  [ "$(fault)" = "no_keys invalid" ]
  call ctm.tenant.show '{"tenant":"acme"}'
  [ "$(jl '.result | (.own_quota | tag) + " " + (.ssh_keys | length | tostring)')" = "!!bool 2" ]
}

@test "door: discover has the door's methods alone, with their schemas; version, and no other tool's" {
  door
  call rpc.discover
  [ "$(jl '.result.methods | map(.name) | sort | join(" ")')" = "anfs.version.show ctm.bucket.create ctm.bucket.list ctm.bucket.remove ctm.bucket.show ctm.bucket.update ctm.bucket_key.create ctm.bucket_key.list ctm.bucket_key.remove ctm.dns_record.create ctm.dns_record.list ctm.dns_record.remove ctm.dns_record.show ctm.dns_record.update ctm.dns_zone.create ctm.dns_zone.list ctm.dns_zone.remove ctm.dns_zone.show ctm.image.create ctm.image.list ctm.image.remove ctm.image.show ctm.instance.attach ctm.instance.create ctm.instance.down ctm.instance.list ctm.instance.remove ctm.instance.restart ctm.instance.show ctm.instance.up ctm.instance.update ctm.public_address.connect ctm.public_address.create ctm.public_address.disconnect ctm.public_address.list ctm.public_address.remove ctm.public_address_pool.list ctm.security_group.create ctm.security_group.list ctm.security_group.remove ctm.security_group.update ctm.storage_pool.list ctm.tenant.apply ctm.tenant.create ctm.tenant.list ctm.tenant.plan ctm.tenant.show ctm.tenant.test ctm.tenant.update rpc.discover" ]
  [ "$(jl '.result.methods[] | select(.name == "ctm.instance.create") | .params | map(.name) | map(select(. != "rpc_timeout")) | join(" ")')" = "site image cores memory disk ssh_public_key tenant_keys console_user console_password_hash no_public_address security_group yes tenant name streaming" ]
  [ "$(jl '.result.methods[] | select(.name == "ctm.instance.attach") | [(.params | map(.name + " " + .schema.type) | join(",")), .["x-anfs-grant"], .result.schema.properties.open.type] | join("; ")')" = "site string,cols integer,rows integer,tenant string,name string; terminal; boolean" ]
  [ "$(jl '.result.methods[] | select(.name == "ctm.instance.down") | .params[] | select(.name == "force") | .schema.type')" = boolean ]
  [ "$(jl '.result.methods[] | select(.name == "ctm.tenant.update") | .params[] | select(.name == "ssh_public_key") | .schema.anyOf[1].type')" = array ]
  [ "$(jl '.result.methods[] | select(.name == "rpc.discover") | .params | length')" = 0 ]
  [ "$(jl '.result.methods[] | select(.name == "ctm.tenant.apply") | .params[] | select(.name == "plan") | .["x-anfs-option"]')" = --plan ]
  [ "$(jl '.result["x-anfs-tools"] | keys | join(" ")')" = ctm ]
  [ "$(jl '.result.components.schemas | has("Messages")')" = true ]
  call anfs.version.show
  [[ "$(jl .result.version)" =~ ^[0-9]+\.[0-9]+ ]]
  [ "$(jl '.result | has("tools") | tostring')" = false ]
}

@test "door: discover of one method has it alone, a secret param marked; of one not on the door, nothing" {
  door
  call rpc.discover '{"method":"ctm.instance.create"}'
  [ "$(jl '.result.methods | map(.name) | join(" ")')" = ctm.instance.create ]
  [ "$(jl '.result.methods[0].params | map(select(.["x-anfs-sensitive"] == true) | .name) | join(" ")')" = console_password_hash ]
  [ "$(jl '.result["x-anfs-tools"] | keys | join(" ")')" = ctm ]
  call rpc.discover '{"method":"ctm.instance.attach"}'
  [ "$(jl '.result.methods[0] | .name + " " + (.params | length | tostring)')" = "ctm.instance.attach 5" ]
  : > "$T/asked"
  local m
  for m in '"ctm.tenant.destroy"' '"pcm.container.list"' '"ctm.*"' '"*"' '""' null 3 '["ctm.instance.create"]' '["ctm.tenant.destroy"]'; do
    call rpc.discover "{\"method\":$m}"; [ "$(code)" = -32002 ]
  done
  call rpc.discover '{"method":"ctm.tenant.list","x":1}'; [ "$(code)" = -32602 ]
  call anfs.version.show '{"method":"ctm.tenant.list"}'; [ "$(code)" = -32602 ]
  [ ! -s "$T/asked" ]
}

@test "door: calls run side by side on one connection, each answer with its id" {
  tenant acme 1
  export FAKE_TOFU_WAIT="$T/go"
  door
  call ctm.tenant.plan '{"tenant":"acme"}'
  id="$(jl '.result[] | select(has("result")) | .result.plan')"
  # an apply that waits, and reads that are answered meanwhile
  python3 - "$(SOCK)" "$T/go" "$id" > "$T/got" <<'P' 3>&-
import json, os, socket, sys
s = socket.socket(socket.AF_UNIX); s.settimeout(90); s.connect(sys.argv[1])
def ask(i, m, p): s.sendall(json.dumps({"jsonrpc": "2.0", "id": i, "method": m, "params": p}).encode() + b"\n")
f = s.makefile("r")
ask("up", "ctm.tenant.apply", {"tenant": "acme", "plan": sys.argv[3], "yes": True, "streaming": True})
for l in f:
    if "applying" in l: break
print(l, end="")
for i in range(3): ask(i, "ctm.tenant.show", {"tenant": "acme"})
seen = 0
for l in f:
    print(l, end="")
    r = json.loads(l)
    if r.get("id") in (0, 1, 2):
        seen += 1
        assert r["result"]["status"] == "applying", l
    if seen == 3: open(sys.argv[2], "w").close(); seen += 1
    if r.get("id") == "up": break
P
  cat "$T/got"
  output="$(cat "$T/got")"
  [ "$(yq -p=json -oy '.params.id' <<< "$(head -n 1 "$T/got")")" = up ]
  [ "$(tail -n 1 "$T/got" | yq -p=json -oy '.id + " " + (.result.exit | tostring)')" = "up 0" ]
  grep -q '"item": "instance web1"' "$T/got"
}

@test "door: the caller gone in the middle of an apply: it ends, and is told truly" {
  tenant acme 1
  export FAKE_TOFU_WAIT="$T/go"
  door
  call ctm.tenant.plan '{"tenant":"acme"}'
  id="$(jl '.result[] | select(has("result")) | .result.plan')"
  local streaming
  for streaming in true false; do
    rm -f "$T/go" "$T/go.on"
    python3 - "$(SOCK)" "$id" "$streaming" "$T/go.on" <<'P'
import json, os, socket, sys, time
s = socket.socket(socket.AF_UNIX); s.connect(sys.argv[1])
s.sendall(json.dumps({"jsonrpc": "2.0", "id": 1, "method": "ctm.tenant.apply",
                      "params": {"tenant": "acme", "plan": sys.argv[2], "yes": True, "streaming": sys.argv[3] == "true"}}).encode() + b"\n")
while not os.path.exists(sys.argv[4]): time.sleep(0.05)
P
    call ctm.tenant.show '{"tenant":"acme"}'
    [ "$(jl .result.status)" = applying ]
    touch "$T/go"
    applied() { [ "$(cut -d' ' -f1 "$STATE/sites/lab/lab/acme/record")" = ok ]; }
    until_ok applied
    call ctm.tenant.show '{"tenant":"acme"}'
    [ "$(jl .result.status)" = ok ]
    call ctm.instance.list '{"tenant":"acme"}'
    [ "$(jl '.result[0] | .status + " " + .address')" = "running 10.43.1.11" ]
    # again, from nothing
    pve_set '.vms = {"1041": .vms["1041"]} | .vnets = {} | .pools = {"ctm": "cim"}'
    rm -r "$STATE/sites/lab"
  done
}

@test "door: an apply that fails says why, in the provider's words, and no secret" {
  tenant acme 1
  export FAKE_TOFU_FAIL=apply FAKE_TOFU_QUOTE="- Reason: Parameter verification failed. (sshkeys: invalid format)"
  door
  call ctm.tenant.plan '{"tenant":"acme"}'
  call ctm.tenant.apply "{\"tenant\":\"acme\",\"yes\":true,\"plan\":\"$(jl '.result[] | select(has("result")) | .result.plan')\"}"
  [ "$(code)" = 1 ]
  [[ "$(jl .error.message)" == *"stopped part way: "*"(sshkeys: invalid format)"* ]]
  no_secret
}

@test "door: closed in the middle of an apply, the apply ends" {
  tenant acme 1
  export FAKE_TOFU_WAIT="$T/go"
  door
  call ctm.tenant.plan '{"tenant":"acme"}'
  id="$(jl '.result[] | select(has("result")) | .result.plan')"
  say_and_wait() { call ctm.tenant.apply "{\"tenant\":\"acme\",\"plan\":\"$id\",\"yes\":true,\"streaming\":true}"; }
  say_and_wait > /dev/null 2>&1 3>&- &
  until_ok test -e "$T/go.on"
  kill "$DOOR_PID"; wait "$DOOR_PID" || true
  touch "$T/go"
  applied() { [ "$(cut -d' ' -f1 "$STATE/sites/lab/lab/acme/record")" = ok ]; }
  until_ok applied
  run "$CTM" show acme --json
  [ "$(yq -p=json .status <<< "$output")" = ok ]
}

@test "door: join is one connection to it on stdin and stdout, whatever ssh was asked to run" {
  tenant acme 1
  local door_py="$PKG/home/.local/lib/anfs/tools/ctm/sh/door.py"
  # as sshd starts it: no PATH to speak of, and nothing of anfs
  join() { env -i PATH=/usr/bin:/bin HOME="$HOME" XDG_RUNTIME_DIR="$T/run" SSH_ORIGINAL_COMMAND="sh -c id" python3 -IB "$door_py" join; }
  run join </dev/null
  [ "$status" -ne 0 ]
  [[ "$output" == *"the door is not open here"* ]]
  door
  # the caller's end comes first: the answers still do
  run join <<< '{"jsonrpc":"2.0","id":7,"method":"ctm.tenant.list"}
{"jsonrpc":"2.0","id":8,"method":"ctm.nothing"}'
  echo "$output"
  [ "$status" -eq 0 ]
  [ "${#lines[@]}" -eq 2 ]
  [ "$(grep '"id": *7' <<< "$output" | yq -p=json '.result[0].tenant')" = lab/acme ]
  [ "$(grep '"id": *8' <<< "$output" | yq -p=json .error.code)" = -32002 ]
  # the door's end is the end, though the caller's stdin is still open
  sleep 20 3>&- | { join; echo "ended $?" > "$T/ended"; } 3>&- &
  sleep 2
  kill "$DOOR_PID"
  until_ok grep -q 'ended 0' "$T/ended"
}

@test "door: up writes and starts its service, down takes it away; nothing else opens it" {
  cat > "$T/bin/systemctl" <<S
#!/usr/bin/env bash
echo "\$*" >> "$T/systemctl"
case "\$*" in
  *" restart ctm-door.service") XDG_RUNTIME_DIR="$T/run" setsid "$CTM" __door > "$T/door.log" 2>&1 3>&- & echo \$! > "$T/door.pid" ;;
  *"disable --now ctm-door.service") kill "\$(cat "$T/door.pid")" ;;
  *show*) printf 'ActiveState=active\nMainPID=%s\n' "\$(cat "$T/door.pid" 2>/dev/null || echo 0)" ;;
esac
S
  printf '#!/bin/sh\necho yes\n' > "$T/bin/loginctl"
  chmod +x "$T/bin/systemctl" "$T/bin/loginctl"
  local unit="$XDG_CONFIG_HOME/systemd/user/ctm-door.service"
  run "$CTM" door status --json
  echo "$output"
  [ "$status" -eq 1 ]
  [ "$(yq -p=json -oy '.status + " " + (.answering | tostring)' <<< "$output")" = "not installed false" ]
  run "$CTM" door up -n
  [ "$status" -eq 0 ]
  [ ! -e "$unit" ]; [ ! -e "$T/systemctl" ]
  run "$CTM" door up
  echo "$output"
  [ "$status" -eq 0 ]
  DOOR_PID="$(cat "$T/door.pid")"
  cat "$unit"
  grep -q '^ExecStart=.*/ctm __door$' "$unit"
  grep -q '^KillMode=process$' "$unit"
  run "$CTM" door status --json
  [ "$status" -eq 0 ]
  [ "$(yq -p=json -oy '.status + " " + .socket + " " + (.methods | length | tostring)' <<< "$output")" = "running $(SOCK) 48" ]
  # the package's removal closes it; a reinstall does not
  _ANFS_LIB_DIR="$ANFS_LIB" bash -c 'keep_tracker=true; . "$1"; post_remove' _ "$PKG/install.sh"
  [ -e "$unit" ]
  _ANFS_LIB_DIR="$ANFS_LIB" bash -c '. "$1"; post_remove' _ "$PKG/install.sh"
  [ ! -e "$unit" ]; [ ! -e "$(SOCK)" ]
}

@test "door: a tenant's own image saved, listed, used and removed; another's by its name, file or VM is as none" {
  local beta='{"owner": "beta", "name": "gold", "volid": "nas-images:import/ctm.beta.gold.qcow2", "disk": 10737418240, "size": 1000, "created": 1798825674}' v
  tenant acme 1; tenant beta 2
  offer ".images.own = [$beta]"
  export _CTM_ANSWER_WAIT=1
  "$CTM" apply acme -y >/dev/null 2>&1
  door
  call ctm.image.create '{"tenant":"acme","name":"base","instance":"web1"}'
  [ "$(jl '.result[] | select(has("result")) | .result | .name + " " + .disk')" = "base 10G" ]
  call ctm.image.list '{"tenant":"acme","site":"lab"}'
  [ "$(jl '.result | map(select(.kind == "own") | .name) | join(" ")')" = base ]
  call ctm.image.list '{"site":"lab"}'
  [[ "$output" != *base* && "$output" != *gold* ]]
  for v in gold none; do
    call ctm.image.show "{\"tenant\":\"acme\",\"name\":\"$v\"}"; [ "$(fault)" = "name unknown" ]
    call ctm.image.remove "{\"tenant\":\"acme\",\"name\":\"$v\"}"; [ "$(fault)" = "name unknown" ]
  done
  for v in ctm.beta.gold nas-images:import/ctm.beta.gold.qcow2 ../beta.gold; do
    call ctm.image.remove "{\"tenant\":\"acme\",\"name\":\"$v\"}"; [[ "$output" == *'"error"'* ]]
  done
  for v in 4300201 4300101 gold; do
    call ctm.image.create "{\"tenant\":\"acme\",\"name\":\"x\",\"instance\":\"$v\"}"; [ "$(fault)" = "instance unknown" ]
  done
  # what it does not take
  call ctm.image.create '{"tenant":"acme","name":"x","instance":"web1","vm":"4300201"}'; [[ "$output" == *'"error"'* ]]
  [ "$(grep -c '^cluster image' "$T/cim.log")" = 1 ]
  call ctm.image.remove '{"tenant":"acme","name":"base"}'
  [ "$(jl '.result[] | select(has("result")) | .result.state')" = removed ]
  [ "$(yq -p=json -o=json -I=0 '[.images.own[].name]' "$FAKE_OFFER")" = '["gold"]' ]
}
