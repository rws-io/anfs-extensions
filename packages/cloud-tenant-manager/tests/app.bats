#!/usr/bin/env bats
# What a program needs of ctm: instances and images, a plan's id, an apply that outlives its caller.

bats_require_minimum_version 1.5.0
load helper
setup() { ctm_setup; }
teardown() { ctm_teardown; }

FOUR='{instances: 4, cores: 4, memory: 4G, disk: 40G}'
new() { run --separate-stderr "$CTM" instance create "$@"; echo "$output$stderr"; }
sized=(--image debian-13 --cores 1 --memory 512M --disk 10G --tenant-keys)
# the field and the code of a refusal
refused() { [ "$status" -eq "$1" ]; [ "$(yq -p=json -oy '.field + " " + .code' <<< "${stderr_lines[-1]}")" = "$2" ]; }

# --- instances ---

@test "instance create: the entry is written, all else in the file as it was" {
  tenant acme 1 '{}' "$FOUR"
  F="$ANFS_CTM_TENANTS_DIR/lab/acme/lab.yml"
  cat > "$F" <<'Y'
# acme's, at the lab
networks: {default: {}} # one

# what runs
instances:
  # the first
  web1: {image: debian-13, cores: 1, memory: 512M, disk: 10G} # keep
  db1:
    image: debian-13-20261101
    cores: 1
    memory: 1G # more
    disk: 5G
# the end
Y
  chmod 644 "$F"
  cp "$F" "$T/was"
  new acme web2 "${sized[@]}" --json
  [ "$status" -eq 0 ]
  [ "$(jl .result.name) $(jl .result.status) $(jl .result.tenant) $(jl .result.site)" = "web2 pending lab/acme lab" ]
  cat "$F"
  [ "$(stat -c %a "$F")" = 644 ]
  [ "$(yq '.instances.web2 | @json' "$F")" = '{"image":"debian-13","cores":1,"memory":"512M","disk":"10G","tenant_keys":true}' ]
  # every line that was there but the blank ones, in its order; one more
  [ "$(diff -B "$T/was" "$F" | grep -c '^<')" = 0 ]
  [ "$(diff -B "$T/was" "$F" | grep -c '^>')" = 1 ]
  grep -qx '  web2: {image: debian-13, cores: 1, memory: 512M, disk: 10G, tenant_keys: true}' "$F"
  run "$CTM" validate acme
  [ "$status" -eq 0 ]
  # the file ctm create writes
  echo "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGV4YW1wbGVleGFtcGxlZXhhbXBsZWV4YW1wbGVleGFt op" > "$T/id.pub"
  "$CTM" create lab/beta --site lab --ssh-key "$T/id.pub"
  new beta a "${sized[@]}"
  [ "$status" -eq 0 ]
  grep -q '^# lab/beta at lab' "$ANFS_CTM_TENANTS_DIR/lab/beta/lab.yml"
  # cim is asked for one thing, whether there are public addresses
  [ "$(sort -u "$T/cim.log")" = "network address list --json --site lab" ]
  [ ! -s "$FAKE_TOFU_LOG" ]
}

@test "instance create: what is wrong names its field, and nothing is written" {
  tenant acme 1 '{web1: {image: debian-13, cores: 1, memory: 512M, disk: 10G}}'
  F="$ANFS_CTM_TENANTS_DIR/lab/acme/lab.yml"; cp "$F" "$T/was"
  new acme web1 "${sized[@]}" --json; refused 73 "name taken"
  new acme Web "${sized[@]}" --json; refused 64 "name invalid"
  new acme $'a\nb' "${sized[@]}" --json; refused 64 "name invalid"
  new acme b --cores 1 --memory 512M --disk 10G --json; refused 64 "image required"
  new acme b "${sized[@]:0:4}" --tenant-keys --memory 512 --disk 10G --json; refused 64 "memory invalid"
  [[ "$stderr" == *"write 512M or 2G"* ]]
  new acme b "${sized[@]:0:4}" --tenant-keys --memory 128M --disk 10G --json; refused 64 "memory invalid"
  new acme b "${sized[@]:0:6}" --tenant-keys --disk 1G --json; refused 64 "disk invalid"
  new acme b --image debian-13 --cores 1.5 --memory 512M --disk 10G --tenant-keys --json; refused 64 "cores invalid"
  new acme b --image 'x, cores: 9' --cores 1 --memory 512M --disk 10G --tenant-keys --json; refused 64 "image invalid"
  # over the quota, with its numbers
  new acme b --image debian-13 --cores 2 --memory 1G --disk 10G --tenant-keys --json; refused 64 "cores invalid"
  [[ "$stderr" == *"cores: 3 asked for by 2 instances, the quota is 2; "*"memory: 1536M"* ]]
  # one too many is no field's fault
  tenant acme 1 '{web1: {image: debian-13, cores: 1, memory: 256M, disk: 5G}}' '{instances: 1, cores: 4, memory: 4G, disk: 40G}'
  cp "$F" "$T/was"
  new acme b "${sized[@]}" --json
  [ "$status" -eq 1 ]
  [[ "${stderr_lines[-1]}" == "ctm: over the quota at lab: instances: 2 asked for by 2 instances, the quota is 1" ]]
  cmp "$F" "$T/was"
  # a file that is wrong already is not written to
  echo "extra: 1" >> "$F"; cp "$F" "$T/was"
  new acme b "${sized[@]}" --json
  [ "$status" -eq 1 ]
  [[ "${stderr_lines[-1]}" == *"extra: not a key ctm knows"* ]]
  cmp "$F" "$T/was"
}

@test "instance create: several at once, none lost, the quota held" {
  tenant acme 1 '{}' '{instances: 4, cores: 4, memory: 2G, disk: 40G}'
  local i pids=() ok=0
  for i in 1 2 3 4 5 6; do
    until "$CTM" instance create acme "w$i" "${sized[@]}" --json > "$T/out$i" 2> "$T/err$i"; do grep -q 'another ctm' "$T/err$i" || exit 1; done &
    pids+=($!)
  done
  for i in "${pids[@]}"; do ! wait "$i" || ok=$((ok + 1)); done
  cat "$ANFS_CTM_TENANTS_DIR/lab/acme/lab.yml" "$T"/err*
  [ "$ok" = 4 ]
  [ "$(yq '.instances | length' "$ANFS_CTM_TENANTS_DIR/lab/acme/lab.yml")" = 4 ]
  [ "$(cat "$T"/err* | grep -c 'over the quota')" = 2 ]
}

@test "create: two tenants at once are given two numbers" {
  local i pids=()
  for i in a b c; do "$CTM" create "lab/$i" --site lab & pids+=($!); done
  for i in "${pids[@]}"; do wait "$i"; done
  [ "$(cat "$ANFS_CTM_TENANTS_DIR"/lab/*/tenant.yml | grep -o 'number: [0-9]*' | sort -u | wc -l)" = 3 ]
  run --separate-stderr "$CTM" create lab/a --site lab --json; refused 73 "tenant taken"
  run --separate-stderr "$CTM" create Acme --site lab --json; refused 64 "tenant invalid"
  run --separate-stderr "$CTM" create lab/d --json; refused 64 "site required"
  run --separate-stderr "$CTM" create lab/d --site lab --memory 1 --json; refused 64 "memory invalid"
}

@test "instance list: pending, running, stopped, unknown, and what each is" {
  tenant acme 1 '{web1: {image: debian-13, cores: 1, memory: 512M, disk: 10G}}'
  is() { run --separate-stderr "$CTM" instance list acme --json; echo "$output$stderr"; [ "$status" -eq 0 ]; [ "$(yq -p=json -oy -r "$1" <<< "$output")" = "$2" ]; }
  is '.[0] | .name + " " + .status' "web1 pending"
  # never applied: the cluster is not asked
  [ ! -s "$T/calls" ]
  "$CTM" apply acme -y
  is '.[0] | @json' '{"name":"web1","status":"running","state":"running","site":"lab","address":"10.43.1.11","image":"debian-13","public_address":null,"security_groups":[],"open":[],"public_address_kind":null,"public_address_name":null,"dynamic_address":false,"vmid":4300101,"node":"pve3","cores":1,"memory":"512M","disk":"10G","console_user":null,"ssh_public_key":null,"tenant_keys":true}'
  pve_set '.vms["4300101"].status = "stopped" | .vms["4300101"].node = "pve1"'
  is '.[0] | .status + " " + .node' "stopped pve1"
  "$CTM" instance create acme web2 --image debian-13 --cores 1 --memory 512M --disk 10G --tenant-keys
  is '[.[] | .name + " " + .status] | join(",")' "web1 stopped,web2 pending"
  is '.[1].address' null
  run "$CTM" instance list acme
  [ "$(tr '\t' ' ' <<< "$output" | sed 's/ -/ /g; s/ *$//')" = $'web1 stopped running lab 10.43.1.11 debian-13\nweb2 pending running lab  debian-13' ]
  run "$CTM" instance show acme web1 --json
  [ "$(yq -p=json -oy '.status + " " + (.vmid | tostring) + " " + .address' <<< "$output")" = "stopped 4300101 10.43.1.11" ]
  run --separate-stderr "$CTM" instance show acme nope --json
  refused 1 "name unknown"
  # gone from its pool: it is not made any more
  pve_set 'del(.vms["4300101"])'
  is '.[0].status' pending
  # the cluster silent, then cim: unknown, why, and the rest of the list
  kill "$PVE_PID"; wait "$PVE_PID" 2>/dev/null || true
  is '[.[] | .name + " " + .status] | join(",")' "web1 unknown,web2 pending"
  is '.[0].node' null
  [[ "$stderr" == *"whether its instances run is not known: "*"does not answer"* ]]
  printf '#!/bin/sh\necho no site >&2; exit 1\n' > "$T/bin/cim"
  is '.[0].status' unknown
  [[ "$stderr" == *"no site"* ]]
  no_secret
}

@test "image list: the site's, and which one a name without its date means" {
  run "$CTM" image list --site lab --json
  [ "$status" -eq 0 ]
  [ "$(yq -p=json -oy -r '.[] | .name + " " + (.latest // "-")' <<< "$output")" = "debian-13-20261101 -"$'\n'"debian-13-20261217 debian-13" ]
  run --separate-stderr "$CTM" image list --json; refused 64 "site required"
  run --separate-stderr "$CTM" image list --site=--x --json; refused 64 "site invalid"
  offer '.images.ok = false | .images.why = "no storage today"'
  run "$CTM" image list --site lab
  [ "$status" -eq 1 ]
  [[ "$output" == *"lab does not offer images: no storage today"* ]]
}

@test "create: the key as text or as a file; what is not a public key is refused, never quoted" {
  local pub="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGV4YW1wbGVleGFtcGxlZXhhbXBsZWV4YW1wbGVleGFt op@home"
  "$CTM" create lab/acme --site lab --ssh-public-key "$pub"
  [ "$(yq '.ssh_keys[0]' "$ANFS_CTM_TENANTS_DIR/lab/acme/tenant.yml")" = "$pub" ]
  local bad
  for bad in "-----BEGIN OPENSSH PRIVATE KEY-----" "$pub"$'\n'"SECRETLINE" 'ssh-ed25519 AAAA x" ]' "SECRETLINE"; do
    run --separate-stderr "$CTM" create lab/beta --site lab --ssh-public-key="$bad" --json
    refused 1 "ssh-public-key invalid"
    [[ "$output$stderr" != *PRIVATE* && "$output$stderr" != *SECRETLINE* && "$output$stderr" != *AAAA* ]]
  done
  echo "$pub" > "$T/id.pub"
  run --separate-stderr "$CTM" create lab/beta --site lab --ssh-public-key "$pub" --ssh-key "$T/id.pub" --json
  refused 64 "ssh-public-key invalid"
  [ ! -e "$ANFS_CTM_TENANTS_DIR/lab/beta" ]
}

@test "locked: 75 says so by its code, not as a stale plan" {
  tenant acme 1
  export FAKE_TOFU_WAIT="$T/go"
  "$CTM" apply acme -y > /dev/null 2>&1 3>&- &
  local pid=$!
  until_ok test -e "$T/go.on"
  run --separate-stderr "$CTM" apply acme --plan "$(printf '%032d' 1)" -y --json; refused 75 "tenant locked"
  new acme web2 "${sized[@]}" --json; refused 75 "tenant locked"
  touch "$T/go"; wait "$pid"
}

# --- a plan's id ---

@test "plan id: the same while nothing changed; apply makes that plan" {
  tenant acme 1
  run "$CTM" plan acme --json; id="$(jl .result.plan)"
  [[ "$id" =~ ^[0-9a-f]{32}$ ]]
  [ "$(jl .result.changes)" = 5 ]
  run "$CTM" plan acme --json
  [ "$(jl .result.plan)" = "$id" ]
  run "$CTM" apply acme --plan "$id" -y --json
  echo "$output"
  [ "$status" -eq 0 ]
  [ "$(pve '.vms["4300101"].pool')" = ctm/acme ]
  # it is done: the state is another now
  run "$CTM" apply acme --plan "$id" -y
  [ "$status" -eq 75 ]
  # a plan of no change has one too
  run "$CTM" plan acme --json; id="$(jl .result.plan)"
  run "$CTM" apply acme --plan "$id" -y
  [ "$status" -eq 0 ]
  run --separate-stderr "$CTM" apply acme --plan 'x' -y --json; refused 64 "plan invalid"
}

@test "plan id: the files, the offer, the state or the cluster changed: 75, nothing applied" {
  tenant acme 1; tenant beta 2
  "$CTM" apply beta -y; : > "$FAKE_TOFU_LOG"
  local F="$ANFS_CTM_TENANTS_DIR/lab/acme/lab.yml" S="$STATE/sites/lab/lab/acme"
  run "$CTM" plan acme --json; id="$(jl .result.plan)"
  cp "$FAKE_PVE_STATE" "$T/was"; cp "$F" "$T/file"; cp "$FAKE_OFFER" "$T/offered"
  stale() {
    run --separate-stderr "$CTM" apply acme --plan "$id" -y --json
    echo "$1: $output$stderr"
    refused 75 "plan stale"
    cmp "$FAKE_PVE_STATE" "$T/was"
    [ ! -e "$S/tfplan" ]; [ ! -e "$S/record" ]
    cp "$T/file" "$F"; cp "$T/offered" "$FAKE_OFFER"
  }
  "$CTM" instance create acme web2 --image debian-13 --cores 1 --memory 512M --disk 10G --tenant-keys; stale "an instance more"
  sed -i 's/cores: 1/cores: 9/' "$F"; stale "over the quota since"
  echo "# a word" >> "$F"; stale "a comment"
  offer '.images.images += [{"name": "debian-13-20270101", "volid": "nas-images:import/debian-13-20270101.qcow2"}]'; stale "a newer image"
  offer '.cpu.type = "host"'; stale "another processor"
  offer '.zone.ok = false'; stale "an offer less"
  echo '{}' > "$S/terraform.tfstate"; stale "the state"
  rm "$S/terraform.tfstate"
  run ! grep -q ' apply ' "$FAKE_TOFU_LOG"
  # another tenant's id is not this one's
  id="$(run "$CTM" plan beta --json; jl .result.plan)"; stale "another tenant's plan"
  # as it was again, the plan holds
  run "$CTM" plan acme --json; id="$(jl .result.plan)"
  run "$CTM" apply acme --plan "$id" -y
  [ "$status" -eq 0 ]
}

@test "plan id: what OpenTofu finds in the cluster is part of it" {
  tenant acme 1
  run "$CTM" plan acme --json; id="$(jl .result.plan)"
  FAKE_TOFU_DRIFT=1 run --separate-stderr "$CTM" apply acme --plan "$id" -y
  echo "$output$stderr"
  [ "$status" -eq 75 ]
  [[ "$stderr" == *"what it would change changed since plan $id"* ]]
  [ "$(pve '.vms | keys | join(" ")')" = 1041 ]
}

@test "plan id: another tenant's things in the plan are refused with it as without" {
  tenant acme 1; tenant beta 2
  "$CTM" apply acme -y; "$CTM" apply beta -y; : > "$FAKE_TOFU_LOG"
  local A="$STATE/sites/lab/lab/acme/terraform.tfstate" B="$STATE/sites/lab/lab/beta/terraform.tfstate"
  run "$CTM" plan acme --json; id="$(jl .result.plan)"
  B="$B" yq -i -p=json -o=json '.["vm/x"] = (load(strenv(B)) | .["vm/web1"])' "$A"
  # the first half as ctm would say it now: the state is as it was planned on, only whose it is is wrong
  now="$( { cat "$ANFS_CTM_TENANTS_DIR/lab/acme/"{tenant,lab}.yml | sha256sum | cut -c1-16; cat "$XDG_CACHE_HOME/anfs/tools/ctm/sites/lab/lab/acme/model.json" "$A"; } | sha256sum | cut -c1-16)"
  run "$CTM" apply acme --plan "$now${id:16}" -y
  echo "$output"
  [ "$status" -eq 1 ]
  [[ "$output" == *"VM 4300201: not lab/acme's"* ]]
  run ! grep -q ' apply ' "$FAKE_TOFU_LOG"
}

# --- an apply and its caller ---

@test "outlive: the reader gone in the middle, the apply ends, and what it did is said" {
  tenant acme 1
  export FAKE_TOFU_WAIT="$T/go"
  local s
  for s in "" "2>&1"; do
    rm -f "$T/go" "$T/go.on" "$T/rc"
    ( set +e; eval '"$CTM" apply acme -y --json '"$s"; echo $? > "$T/rc" ) 2> "$T/err" | head -n 1 > "$T/first" &
    until_ok test -e "$T/go.on"
    until_ok test -s "$T/first"
    run "$CTM" show acme --json
    [ "$(yq -p=json .status <<< "$output")" = applying ]
    touch "$T/go"
    until_ok test -s "$T/rc"
    cat "$T/err" "$T/first"
    [ "$(cat "$T/rc")" = 0 ]
    run "$CTM" show acme --json
    [ "$(yq -p=json .status <<< "$output")" = ok ]
    pve_set '.vms = {"1041": .vms["1041"]} | .vnets = {} | .pools = {"ctm": "cim"}'
    rm -r "$STATE/sites/lab"
  done
}

@test "outlive: all it says arrives, and a killed apply is failed, not applying" {
  tenant acme 1
  run --separate-stderr "$CTM" apply acme -y --json
  [ "$status" -eq 0 ]
  [ "$(jl .summary)" = "lab/acme at lab: applied" ]
  [[ "${lines[-1]}" == '{"next":'* ]]
  tenant acme 1 '{}'
  FAKE_TOFU_WAIT="$T/go" "$CTM" apply acme -y > /dev/null 2>&1 3>&- &
  local pid=$!
  until_ok test -e "$T/go.on"
  kill -KILL "$pid"; wait "$pid" || true
  touch "$T/go"
  run "$CTM" show acme --json
  [ "$(yq -p=json .status <<< "$output")" = failed ]
}

# --- a tenant's quota and keys ---

@test "update: the quota, for every site or one; the rest of the files as it was" {
  local d="$ANFS_CTM_TENANTS_DIR/lab/acme" k="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGV4YW1wbGVleGFtcGxlZXhhbXBsZWV4YW1wbGVleGFt op"
  "$CTM" create lab/acme --site lab --ssh-public-key "$k"
  "$CTM" instance create acme web1 "${sized[@]}"
  "$CTM" -q apply acme -y
  cp "$d/tenant.yml" "$T/was"
  up() { run --separate-stderr "$CTM" update acme "$@"; echo "$*: $status: $output$stderr"; }
  up --cores 4 --memory 4G --json
  [ "$status" -eq 0 ]
  [ "$(grep '^{"result"' <<< "$output" | yq -p=json -o=json -I=0 .result)" = '{"tenant":"lab/acme","site":null,"instances":2,"cores":4,"memory":"4G","disk":"20G","ssh_keys":1,"apply":false}' ]
  cat "$d/tenant.yml"
  sed 's/cores: 2, memory: 1G/cores: 4, memory: 4G/' "$T/was" | cmp - "$d/tenant.yml"
  # no apply is waited for
  run "$CTM" show acme --json
  [ "$(yq -p=json -oy '.status + " " + (.own_quota | tostring) + " " + (.quota[] | select(.name == "cores") | .limit) + " " + .ssh_keys[0]' <<< "$output")" = "ok false 4 $k" ]
  # below what is used, with the numbers
  cp "$d/tenant.yml" "$T/was"
  up --memory 256M --disk 5G --json; refused 64 "memory invalid"
  [[ "$stderr" == *"less than its files use: over the quota at lab: memory: 512M asked for by 1 instance, the quota is 256M; "*"disk: 10G"* ]]
  up --cores 0 --json; refused 64 "cores invalid"
  up --memory 4 --json; refused 64 "memory invalid"
  up --site nope --cores 4 --json; refused 1 "site unknown"
  up; [ "$status" -eq 64 ]
  cmp "$d/tenant.yml" "$T/was"
  up --cores 4 --json; [ "$status" -eq 0 ]; [[ "$output" == *unchanged* ]]
  cmp "$d/tenant.yml" "$T/was"
  # one site's own: the whole of it is written, and tenant.yml's is not its any more
  cp "$d/lab.yml" "$T/lab"
  up --site lab --disk 40G --json; [ "$status" -eq 0 ]
  cat "$d/lab.yml"
  [ "$(yq -o=json -I=0 .quota "$d/lab.yml")" = '{"instances":2,"cores":4,"memory":"4G","disk":"40G"}' ]
  [ "$(diff -B "$T/lab" "$d/lab.yml" | grep -c '^<')" = 0 ]
  cmp "$d/tenant.yml" "$T/was"
  up --site lab --cores 6 --json; [ "$(yq .quota.cores "$d/lab.yml")" = 6 ]
  up --cores 1 --json; [ "$status" -eq 0 ]; [[ "$output" == *"lab has a quota of its own"* ]]
  up --site lab --disk 9G --json; refused 64 "disk invalid"
  run "$CTM" validate acme; [ "$status" -eq 0 ]
  run "$CTM" show acme --json
  [ "$(yq -p=json -oy '(.own_quota | tostring) + " " + (.quota[] | select(.name == "disk") | .limit) + " " + .status' <<< "$output")" = "true 40G ok" ]
}

@test "update: the keys are all of them; what is not a public one is refused, never quoted" {
  local d="$ANFS_CTM_TENANTS_DIR/lab/acme" a="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIG9uZW9uZW9uZW9uZW9uZW9uZW9uZW9uZW9uZW9uZW9u op" b="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHR3b3R3b3R3b3R3b3R3b3R3b3R3b3R3b3R3b3R3b3R3 app@x" c="ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAXRocmVldGhyZWV0aHJlZXRocmVldGhyZWV0aHJlZXRocmVldGhyZWV0aHJlZXRocmVldGhyZWV0aHJlZXRocmVldGhyZWV0aHJlZXRocmVldGhyZWV0aHJlZXRocmVldGhyZWV0aHJlZXRocmVldGhyZWV0aHJlZXRocmVldGhyZWV0aHJlZXRocmVldGhyZWV0aHJlZXRocmVldGhyZWV0aHJlZXRocmVldGhyZWV0aHJlZXRocmVldGhyZWV0aHJlZXRocmVldGhyZWV0aHJlZXRocmVldGhyZWV0aHJlZXRocmVldGhyZWV0aHJlZXRocmVldGhyZWV0aHJlZXh4"
  "$CTM" create lab/acme --site lab
  # a tenant without is fine, and so is its first
  run "$CTM" validate acme; [ "$status" -eq 0 ]
  run "$CTM" update acme --ssh-public-key "$a" --json; echo "$output"
  [ "$status" -eq 0 ]
  [[ "$output" == *'"apply":false'* && "$output" == *"those that exist keep the keys they were made with"* ]]
  run "$CTM" validate acme; [ "$status" -eq 0 ]
  sed -i 's| op$| op # mine|' "$d/tenant.yml"; cat "$d/tenant.yml"
  "$CTM" -q apply acme -y
  "$CTM" update acme --ssh-public-key "$b" --ssh-public-key "$a" --ssh-public-key "$b"
  cat "$d/tenant.yml"
  grep -q ' op # mine' "$d/tenant.yml"
  [ "$(yq -o=json -I=0 .ssh_keys "$d/tenant.yml")" = "[\"$a\",\"$b\"]" ]
  grep -q '# Public keys: who logs in' "$d/tenant.yml"; grep -q '# its own for good' "$d/tenant.yml"
  # no apply is waited for
  run "$CTM" list; echo "$output"; [[ "$output" == *$'\t'ok$'\t'* ]]
  "$CTM" update acme --ssh-public-key "$c" --cores 3
  [ "$(yq -o=json -I=0 '[.ssh_keys, .quota.cores]' "$d/tenant.yml")" = "[[\"$c\"],3]" ]
  cp "$d/tenant.yml" "$T/was"
  local bad
  for bad in "-----BEGIN OPENSSH PRIVATE KEY-----" "$a"$'\n'"SECRETLINE" 'ssh-ed25519 AAAA x" ]' ""; do
    run --separate-stderr "$CTM" update acme --ssh-public-key "$c" --ssh-public-key="$bad" --json
    refused 1 "ssh-public-key invalid"
    [[ "$output$stderr" != *PRIVATE* && "$output$stderr" != *SECRETLINE* && "$output$stderr" != *AAAA* ]]
  done
  run --separate-stderr "$CTM" update acme --site lab --ssh-public-key "$c" --json; refused 64 "ssh-public-key invalid"
  run --separate-stderr "$CTM" update acme --no-keys --ssh-public-key "$c" --json; refused 64 "no_keys invalid"
  cmp "$d/tenant.yml" "$T/was"
  # none, unless an instance would have no way in
  "$CTM" instance create acme web1 "${sized[@]}"
  run --separate-stderr "$CTM" update acme --no-keys --json; echo "$stderr"; refused 64 "no_keys invalid"
  [[ "$stderr" == *"instances.web1.ssh_public_key: nobody could log in"* ]]
  cmp "$d/tenant.yml" "$T/was"
  "$CTM" -q instance remove acme web1
  "$CTM" update acme --no-keys
  [ "$(yq -o=json -I=0 .ssh_keys "$d/tenant.yml")" = "[]" ]
  run "$CTM" validate acme; [ "$status" -eq 0 ]
  "$CTM" update acme --ssh-public-key "$a"
  [ "$(yq -o=json -I=0 .ssh_keys "$d/tenant.yml")" = "[\"$a\"]" ]
}

@test "update: files over their quota are put right by it; two at once lose nothing" {
  tenant acme 1 '{web1: {image: debian-13, cores: 3, memory: 2G, disk: 5G}}'
  run --separate-stderr "$CTM" update acme --cores 2 --json; echo "$stderr"; refused 64 "cores invalid"
  run "$CTM" update acme --cores 4
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$output" == *"still: over the quota at lab: memory: 2G"* ]]
  local i pids=()
  for i in "--memory 8G" "--disk 80G" "--instances 9" "--cores 9"; do
    # shellcheck disable=SC2086
    until "$CTM" update acme $i --json > /dev/null 2> "$T/err$RANDOM"; do sleep 0.1; done &
    pids+=($!)
  done
  for i in "${pids[@]}"; do wait "$i"; done
  [ "$(yq -o=json -I=0 .quota "$ANFS_CTM_TENANTS_DIR/lab/acme/tenant.yml")" = '{"instances":9,"cores":9,"memory":"8G","disk":"80G"}' ]
}
