#!/usr/bin/env bats
# An instance's cores, memory and disk changed, and a key of its own: the files and what ctm says of
# them, against the stand-ins. What the provider does with it is provider.bats'.

bats_require_minimum_version 1.5.0
load helper
setup() { ctm_setup; F="$ANFS_CTM_TENANTS_DIR/lab/acme/lab.yml"; }
teardown() {
  [[ -z "${DOOR_PID:-}" ]] || kill "$DOOR_PID" 2>/dev/null || true
  ctm_teardown
}

FOUR='{instances: 4, cores: 4, memory: 4G, disk: 40G}'
sized=(--image debian-13 --cores 1 --memory 512M --disk 10G --tenant-keys)
KEY='ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIG93bm93bm93bm93bm93bm93bm93bm93bm93bm93bm93 app@web: 1, #2'
# how a private one begins; there is none here
PEM='-----BEGIN OPENSSH PRIVATE KEY-----'
go() { run --separate-stderr "$CTM" "$@"; echo "$*: $status: $output$stderr"; }
up() { go instance update acme "$@" --json; }
refused() { [ "$status" -eq "$1" ]; [ "$(yq -p=json -oy '.field + " " + .code' <<< "${stderr_lines[-1]}")" = "$2" ]; }
res() { grep '^{"result"' <<< "$output" | yq -p=json -o=json -I=0 .result; }
web1() { N="${1:-web1}" yq -o=json -I=0 '.instances[strenv(N)]' "$F"; }

@test "instance update: what is named is changed, all else in the file as it was; nothing asked of a cluster" {
  tenant acme 1 '{}' "$FOUR"
  cat > "$F" <<'Y'
# acme's
networks: {default: {}} # one
instances:
  # the first
  web1: {image: debian-13, cores: 1, memory: 512M, disk: 10G} # keep
  db1:
    image: debian-13-20261101
    cores: 1 # few
    memory: 1G
    disk: 5G
Y
  chmod 644 "$F"; cp "$F" "$T/was"
  up web1 --cores 2 --disk 20G
  [ "$status" -eq 0 ]
  [ "$(res)" = '{"tenant":"lab/acme","site":"lab","name":"web1","cores":2,"memory":"512M","disk":"20G","changed":true,"made":false,"apply":true}' ]
  up db1 --memory 1536M
  [ "$status" -eq 0 ]
  cat "$F"
  sed 's/cores: 1, memory: 512M, disk: 10G/cores: 2, memory: 512M, disk: 20G/; s/memory: 1G$/memory: 1536M/' "$T/was" | cmp - "$F"
  [ "$(stat -c %a "$F")" = 644 ]
  # so already
  cp "$F" "$T/was"
  up web1 --cores 2 --memory 512M
  [ "$status" -eq 0 ]
  [ "$(res | yq -p=json '.changed')" = false ]
  cmp "$F" "$T/was"
  # one not made yet is what it is made as, a smaller disk too
  up web1 --disk 5G
  [ "$status" -eq 0 ]
  [ "$(web1)" = '{"image":"debian-13","cores":2,"memory":"512M","disk":"5G"}' ]
  [ ! -s "$T/cim.log" ]; [ ! -s "$FAKE_TOFU_LOG" ]; [ ! -s "$T/calls" ]
}

@test "instance update: what is wrong names its field, and nothing is written" {
  tenant acme 1 '{web1: {image: debian-13, cores: 1, memory: 512M, disk: 10G}, web2: {image: debian-13, cores: 1, memory: 512M, disk: 10G}}' '{instances: 2, cores: 3, memory: 2G, disk: 30G}'
  cp "$F" "$T/was"
  up web1; refused 64 "cores required"
  up web1 --cores 0; refused 64 "cores invalid"
  up web1 --cores=; refused 64 "cores invalid"
  up web1 --cores 1.5; refused 64 "cores invalid"
  up web1 --memory 2; refused 64 "memory invalid"
  up web1 --memory=; refused 64 "memory invalid"
  up web1 --memory 128M; refused 64 "memory invalid"
  up web1 --disk 1G; refused 64 "disk invalid"
  up web1 --disk 10M; refused 64 "disk invalid"
  # over the quota, by its numbers
  up web1 --cores 3; refused 64 "cores invalid"
  [[ "$stderr" == *"over the quota at lab: cores: 4 asked for by 2 instances, the quota is 3"* ]]
  up web1 --cores 2 --memory 2G --disk 10G; refused 64 "memory invalid"
  up web1 --disk 21G; refused 64 "disk invalid"
  up nope --cores 2; refused 1 "name unknown"
  up web1 --cores 2 --site sin; refused 1 "site unknown"
  cmp "$F" "$T/was"
  # files over their quota are put right by it, not made worse, and no other's fault is this option's
  yq -i '.quota.cores = 1' "$ANFS_CTM_TENANTS_DIR/lab/acme/tenant.yml"
  up web1 --disk 11G
  [ "$status" -eq 1 ]; [[ "${stderr_lines[-1]}" == "ctm: over the quota at lab: cores: 2 asked for"* ]]
  cmp "$F" "$T/was"
  yq -i '.quota.cores = 3 | .quota.memory = "768M"' "$ANFS_CTM_TENANTS_DIR/lab/acme/tenant.yml"
  up web1 --memory 256M; [ "$status" -eq 0 ]
  # out of the file, and there until an apply
  "$CTM" -q apply acme -y
  "$CTM" -q instance remove acme web1
  up web1 --cores 2; refused 1 "name removed"
}

@test "instance update: a disk is no smaller than the last apply made it; before an apply the old is taken back" {
  tenant acme 1 '{web1: {image: debian-13, cores: 1, memory: 512M, disk: 10G}}' "$FOUR"
  "$CTM" -q apply acme -y
  cp "$F" "$T/was"
  up web1 --disk 9G; refused 64 "disk invalid"
  [[ "$stderr" == *"9G is less than the 10G it has"* ]]
  up web1 --cores 2 --disk 30G; [ "$status" -eq 0 ]
  [ "$(res | yq -p=json '.made')" = true ]
  [[ "$output" == *"cuts web1's power and starts it again"* ]]
  go list --json; [[ "$output" == *changed* ]]
  # smaller than the file's, and not than the disk
  up web1 --disk 20G; [ "$status" -eq 0 ]
  up web1 --disk 9G; refused 64 "disk invalid"
  up web1 --cores 1 --disk 10G; [ "$status" -eq 0 ]
  cmp "$F" "$T/was"
  go show acme --json; [ "$(yq -p=json .status <<< "$output")" = ok ]
  up web1 --disk 20G; [[ "$output" == *"its filesystem grows at its next start"* ]]
  "$CTM" -q apply acme -y
  up web1 --disk 19G; refused 64 "disk invalid"
  # an apply that failed: the disk is held to what the last good one made, and the plan to what is there
  up web1 --disk 25G; [ "$status" -eq 0 ]
  FAKE_TOFU_FAIL=apply go apply acme -y; [ "$status" -eq 1 ]
  up web1 --disk 19G; refused 64 "disk invalid"
  FAKE_TOFU_FAIL=apply go apply acme -y; [ "$status" -eq 1 ]
  up web1 --disk 20G; [ "$status" -eq 0 ]
  go plan acme; [ "$status" -eq 0 ]; [[ "$output" == *"no change"* ]]
  go apply acme -y; [ "$status" -eq 0 ]
  [ "$(yq -p=json 'has("applied")' "$STATE/sites/lab/lab/acme/model.json")" = false ]
}

@test "instance update: the plan's row is an update; it is applied by its id; the other's is no row" {
  tenant acme 1 '{web1: {image: debian-13, cores: 1, memory: 512M, disk: 10G}, web2: {image: debian-13, cores: 1, memory: 512M, disk: 10G}}' "$FOUR"
  "$CTM" -q apply acme -y
  up web1 --cores 2 --memory 1G --disk 20G
  go plan acme --json
  [ "$(jl .result.changes)" = 1 ]
  [ "$(grep '^{"item":"instance web1"' <<< "$output" | yq -p=json -oy '.status + " " + (.detail | contains("it restarts") | tostring)')" = "plan true" ] || [[ "$output" == *'instance web1'*update*'it restarts'* ]]
  id="$(jl .result.plan)"
  go apply acme --plan "$id" -y; [ "$status" -eq 0 ]
  go test acme; [ "$status" -eq 0 ]
}

@test "plan: an instance that would be made again for its size, or a disk that shrinks, is refused, and not applied" {
  tenant acme 1 '{web1: {image: debian-13, cores: 1, memory: 512M, disk: 10G}}' "$FOUR"
  "$CTM" -q apply acme -y
  cp "$FAKE_PVE_STATE" "$T/was"
  "$CTM" -q instance update acme web1 --cores 2
  local c
  for c in "plan acme" "apply acme -y"; do
    # shellcheck disable=SC2086
    FAKE_TOFU_REBUILD=1 go $c --json
    [ "$status" -eq 1 ]
    [[ "${stderr_lines[-1]}" == *"refused: instance web1: it would be made again, what is on its disk lost, and its image is the same; nothing is changed"* ]]
  done
  run ! grep -q ' apply .*tfplan' <(tail -n 6 "$FAKE_TOFU_LOG")
  cmp "$FAKE_PVE_STATE" "$T/was"
  [ -z "$(find "$HOME" -name tfplan)" ]
  # by hand, in the file
  "$CTM" -q instance update acme web1 --cores 1
  sed -i 's/disk: 10G/disk: 5G/' "$F"
  go apply acme -y
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"instance web1: its disk has 10G and its file says 5G"* ]]
  cmp "$FAKE_PVE_STATE" "$T/was"
  # another image is asked for by its name
  sed -i 's/disk: 5G/disk: 10G/; s/image: debian-13/image: debian-13-20261101/' "$F"
  go plan acme; [ "$status" -eq 0 ]
  [[ "$output" == *"rebuilt, what is on its disk is lost"* ]]
}

@test "ssh key: one of the instance's own, in its file, list and show; no other's" {
  tenant acme 1 '{web1: {image: debian-13, cores: 1, memory: 512M, disk: 10G}}' "$FOUR"
  go instance create acme web2 "${sized[@]}" --ssh-public-key "$KEY" --json; [ "$status" -eq 0 ]
  cat "$F"
  [ "$(K="$KEY" yq '.instances.web2.ssh_public_key == strenv(K)' "$F")" = true ]
  go validate acme; [ "$status" -eq 0 ]
  go instance list acme --json
  [ "$(yq -p=json -o=json -I=0 '[.[] | .ssh_public_key]' <<< "$output")" = "[null,\"$KEY\"]" ]
  go instance show acme web2 --json; [ "$(yq -p=json .ssh_public_key <<< "$output")" = "$KEY" ]
  go instance show acme web1 --json; [ "$(yq -p=json .ssh_public_key <<< "$output")" = null ]
  go plan acme; [ "$status" -eq 0 ]
  local m="$XDG_CACHE_HOME/anfs/tools/ctm/sites/lab/lab/acme/tenant.auto.tfvars.json"
  [ "$(yq -p=json -o=json -I=0 '.tenant | [.ssh_keys | length, (.instances.web1 | has("ssh_public_key")), .instances.web2.ssh_public_key]' "$m")" = "[1,false,\"$KEY\"]" ]
  # a change of size leaves it, and one taken out has it until it is gone
  "$CTM" -q apply acme -y
  up web2 --cores 2; [ "$status" -eq 0 ]
  [ "$(web1 web2 | K="$KEY" yq -p=json '.ssh_public_key == strenv(K)')" = true ]
  "$CTM" -q instance remove acme web2
  go instance show acme web2 --json; [ "$(yq -p=json '.state + " " + .ssh_public_key' <<< "$output")" = "removed $KEY" ]
}

@test "ssh key: its own alone unless the tenant's are asked for; one way in at least" {
  tenant acme 1 '{}' "$FOUR"
  local bare=("${sized[@]:0:8}")
  cp "$F" "$T/was"
  go instance create acme web1 "${bare[@]}" --json; refused 64 "ssh_public_key required"
  cmp "$F" "$T/was"
  go instance create acme web1 "${bare[@]}" --ssh-public-key "$KEY"; [ "$status" -eq 0 ]
  go instance create acme web2 "${bare[@]}" --tenant-keys; [ "$status" -eq 0 ]
  go instance list acme --json
  [ "$(yq -p=json -o=json -I=0 '[.[] | .tenant_keys]' <<< "$output")" = "[false,true]" ]
  go plan acme; [ "$status" -eq 0 ]
  [ "$(yq -p=json -o=json -I=0 '.tenant.instances | [.web1.tenant_keys, .web2 | has("tenant_keys")]' "$XDG_CACHE_HOME/anfs/tools/ctm/sites/lab/lab/acme/tenant.auto.tfvars.json")" = "[false,false]" ]
  # a tenant with no key: the tenant's are none's
  yq -i '.ssh_keys = []' "$ANFS_CTM_TENANTS_DIR/lab/acme/tenant.yml"
  go validate acme; [ "$status" -eq 1 ]
  [[ "$output" == *"web2.ssh_public_key: nobody could log in"* && "$output" != *"web1.ssh_public_key"* ]]
  "$CTM" -q instance remove acme web2
  go validate acme; [ "$status" -eq 0 ]
  cp "$F" "$T/was"
  go instance create acme web3 "${bare[@]}" --tenant-keys --json; [ "$status" -ne 0 ]
  cmp "$F" "$T/was"
}

@test "ssh key: what is not a public one is refused, never quoted, by the command, the file and the door" {
  tenant acme 1 '{}' "$FOUR"
  cp "$F" "$T/was"
  local bad
  for bad in "$PEM" "ssh-ed25519 AAAA x"$'\n'"SECRETLINE" 'ssh-ed25519 AAAA x" ]' SECRETLINE ""; do
    go instance create acme web1 "${sized[@]}" --ssh-public-key="$bad" --json
    refused 64 "ssh_public_key invalid"
    [[ "$output$stderr" != *PRIVATE* && "$output$stderr" != *SECRETLINE* && "$output$stderr" != *AAAA* ]]
  done
  # one with a part missing, or of another kind than it says: Proxmox takes none of them, half way
  for bad in "${KEY:0:40} app" "${KEY:0:80}AAAA app" "ssh-ed25519 AAAA app" "ssh-rsa ${KEY:12}"; do
    go instance create acme web1 "${sized[@]}" --ssh-public-key="$bad" --json
    refused 64 "ssh_public_key invalid"
    [[ "$stderr" == *"not a whole public key"* && "$stderr" != *AAAA* ]]
    go update acme --ssh-public-key="$bad" --json; refused 1 "ssh-public-key invalid"
    go create lab/beta --site lab --ssh-public-key="$bad" --json; refused 1 "ssh-public-key invalid"
  done
  cmp "$F" "$T/was"
  # one written before is no fault of its file's
  printf 'instances:\n  web1: {image: debian-13, cores: 1, memory: 512M, disk: 10G, ssh_public_key: ssh-ed25519 AAAA app}\n' > "$F"
  go validate acme; [ "$status" -eq 0 ]
  for bad in '"'"$PEM"' SECRETLINE"' '[ssh-ed25519 AAAA x]' '"ssh-ed25519 AAAA x\nSECRETLINE"' 5; do
    printf 'instances:\n  web1: {image: debian-13, cores: 1, memory: 512M, disk: 10G, ssh_public_key: %s}\n' "$bad" > "$F"
    go validate acme; [ "$status" -eq 1 ]
    [[ "$output$stderr" == *"web1.ssh_public_key: that is not a public key on one line"* ]]
    [[ "$output$stderr" != *SECRETLINE* ]]
    go instance list acme --json; [[ "$output$stderr" != *SECRETLINE* ]]
    [ "$(yq -p=json length <<< "$output")" = 1 ]
  done
}

@test "door: an instance's update and its key; a private one stops there" {
  tenant acme 1 '{}' "$FOUR"
  rpc_setup
  "$CTM" __door > "$T/door.log" 2>&1 3>&- &
  DOOR_PID=$!
  local s="$T/run/anfs/sockets/ctm.sock"
  until_ok python3 -IB "$PKG/home/.local/lib/anfs/tools/ctm/sh/door.py" ask "$s"
  call() {
    run python3 - "$s" "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"$1\",\"params\":$2}" <<'P'
import socket, sys
s = socket.socket(socket.AF_UNIX); s.settimeout(90); s.connect(sys.argv[1])
s.sendall(sys.argv[2].encode() + b"\n"); s.shutdown(socket.SHUT_WR)
while b := s.recv(65536):
    sys.stdout.write(b.decode())
P
    echo "$output"
  }
  fault() { jl '(.error.data | select(has("field")) | .field + " " + .code) // (.error.message | from_json | .field + " " + .code)'; }
  local new='"tenant":"acme","name":"web1","image":"debian-13","cores":1,"memory":"512M","disk":"10G"'
  for bad in "\"$PEM $SECRET\"" "[\"ssh-ed25519 AAAA a\",\"$SECRET\"]" 5 '""'; do
    call ctm.instance.create "{$new,\"ssh_public_key\":$bad}"; [ "$(fault)" = "ssh_public_key invalid" ]
    [[ "$output" != *"$SECRET"* ]]
  done
  run ! grep -rq "$SECRET" "$XDG_STATE_HOME"
  # one, not a list
  call ctm.instance.create "{$new,\"ssh_public_key\":[\"ssh-ed25519 AAAA a\",\"ssh-ed25519 AAAA b\"]}"; [ -n "$(jl .error.code)" ]
  [ "$(cat "$F")" = "instances: {}" ]
  call ctm.instance.create "{$new,\"ssh_public_key\":\"$KEY\"}"
  call ctm.instance.show '{"tenant":"acme","name":"web1"}'; [ "$(jl .result.ssh_public_key)" = "$KEY" ]
  "$CTM" -q apply acme -y
  call ctm.instance.update '{"tenant":"acme","name":"web1"}'; [ "$(fault)" = "cores required" ]
  call ctm.instance.update '{"tenant":"acme","name":"web1","disk":"5G"}'; [ "$(fault)" = "disk invalid" ]
  call ctm.instance.update '{"tenant":"acme","name":"web1","cores":9}'; [ "$(fault)" = "cores invalid" ]
  call ctm.instance.update '{"tenant":"acme","name":"web1","image":"debian-13"}'; [ "$(jl .error.code)" = -32602 ]
  call ctm.instance.update '{"tenant":"acme","name":"nope","cores":2}'; [ "$(fault)" = "name unknown" ]
  call ctm.instance.update '{"tenant":"acme","name":"web1","site":"lab","cores":2,"memory":"1G","disk":"20G"}'
  [ "$(jl '.result[] | select(has("result")) | .result | [.cores, .memory, .disk, .changed, .made] | join(" ")')" = "2 1G 20G true true" ]
  call ctm.tenant.plan '{"tenant":"acme"}'
  [ "$(jl '.result[] | select(has("result")) | .result.changes')" = 1 ]
  call rpc.discover '{"method":"ctm.instance.update"}'
  [ "$(jl '.result.methods[0].params | map(.name) | map(select(. != "rpc_timeout")) | join(" ")')" = "site cores memory disk public_address no_public_address security_group no_security_groups yes tenant name streaming" ]
}
