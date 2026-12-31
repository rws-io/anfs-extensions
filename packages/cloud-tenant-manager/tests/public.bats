#!/usr/bin/env bats
# A tenant's public addresses and security groups: the files, the steps with cim (its own public.py
# behind fake-cim.py), and that nothing is ever open to an instance that is not there.

bats_require_minimum_version 1.5.0
load helper
setup() { ctm_setup; rpc_setup; public_site acme=1 beta=2; F="$ANFS_CTM_TENANTS_DIR/lab/acme/lab.yml"; }
teardown() {
  [[ -z "${DOOR_PID:-}" ]] || kill "$DOOR_PID" 2>/dev/null || true
  ctm_teardown
}

MANY='{instances: 6, cores: 6, memory: 6G, disk: 60G, public_addresses: 6}'
sized=(--image debian-13 --cores 1 --memory 512M --disk 10G --tenant-keys)
go() { run --separate-stderr "$CTM" "$@"; echo "$*: $status: $output$stderr"; }
ok() { go "$@"; [ "$status" -eq 0 ]; }
refused() { [ "$status" -eq "$1" ]; [ "$(yq -p=json -oy '.field + " " + .code' <<< "${stderr_lines[-1]}")" = "$2" ]; }
res() { grep '^{"result"' <<< "$output" | yq -p=json -o=json -I=0 ".result${1:-}"; }
# An instance's public address, as ctm has it: <address> <kind> <name>. Usage: public <name> [<tenant>]
public() { "$CTM" instance show "${2:-acme}" "$1" --json 2>/dev/null | yq -p=json -oy '[.public_address // "", .public_address_kind // "", .public_address_name // ""] | join(" ")'; }
free() { "$CTM" public-address-pool list --site lab --json | yq -p=json -oy '[.[].free] | join(" ")'; }
status_is() { "$CTM" list --json > "$T/l"; [ "$(yq -p=json -oy '.[] | select(.tenant == "lab/acme") | .status' "$T/l")" = "$1" ] || { cat "$T/l"; return 1; }; }
settled() { status_is ok; ok plan acme; [[ "$output" == *"as its files say: no change"* ]]; ok test acme; order_ok; [ ! -e "$STATE/sites/lab/lab/acme/public.pending" ]; }
# Nothing was restarted, started or stopped at Proxmox
untouched() { ! grep -E 'POST .*status/' "$T/calls"; }

@test "public: the run-through: four instances, each dynamic; each to a static one; a fifth refused; one moved" {
  tenant acme 1 '{}' "$MANY"
  [ "$(free)" = "4 4" ]
  ok security-group create acme web --rule tcp:22:172.31.3.0/24 --rule tcp:443:0.0.0.0/0
  local i
  for i in 1 2 3 4; do ok instance create acme "vm$i" "${sized[@]}" --security-group web; done
  # none is had before an apply, and the plan says what comes
  [ "$(free)" = "4 4" ]
  ok plan acme
  [[ "$output" == *"instance vm1"*create*"; public address a dynamic one; open: tcp:22:172.31.3.0/24, tcp:443:0.0.0.0/0"* ]]
  ok apply acme -y
  [ "$(router | cut -d' ' -f1,2)" = "172.31.1.160 10.43.1.11
172.31.1.161 10.43.1.12
172.31.1.162 10.43.1.13
172.31.1.163 10.43.1.14" ]
  [ "$(router | cut -d' ' -f3 | sort -u)" = "tcp/22<-172.31.3.0/24,tcp/443<-0.0.0.0/0" ]
  [ "$(free)" = "0 4" ]
  [ "$(public vm1)" = "172.31.1.160 dynamic " ]
  settled
  # a fifth has none to have: said before anything is written
  go instance create acme vm5 "${sized[@]}" --json; refused 1 "public_address exhausted"
  : > "$T/calls"; : > "$FAKE_TOFU_LOG"
  for i in 1 2 3 4; do
    ok public-address create acme "s$i"
    ok public-address connect acme "s$i" "vm$i" --json
    [ "$(res)" = "{\"tenant\":\"lab/acme\",\"site\":\"lab\",\"name\":\"s$i\",\"address\":\"172.31.1.$((163 + i))\",\"instance\":\"vm$i\",\"was\":null,\"dynamic\":null,\"changed\":true,\"made\":true}" ]
    [ "$(public "vm$i")" = "172.31.1.$((163 + i)) static s$i" ]
  done
  # each answers on the static one and no longer on the dynamic; nothing restarted, no OpenTofu
  [ "$(router | cut -d' ' -f1,2)" = "172.31.1.164 10.43.1.11
172.31.1.165 10.43.1.12
172.31.1.166 10.43.1.13
172.31.1.167 10.43.1.14" ]
  [ "$(router | cut -d' ' -f3 | sort -u)" = "tcp/22<-172.31.3.0/24,tcp/443<-0.0.0.0/0" ]
  [ "$(free)" = "4 0" ]
  untouched; [ ! -s "$FAKE_TOFU_LOG" ]
  cp "$F" "$T/was"
  go public-address create acme s5 --json
  refused 1 "name exhausted"
  [[ "$stderr" == *"no static public address is free at lab"* ]]
  cmp "$F" "$T/was"
  settled
  # one moved: the one it leaves has a dynamic one again
  ok instance update acme vm1 --no-public-address
  ok public-address disconnect acme s1
  [ "$(public vm1)" = "  " ]
  ok public-address connect acme s2 vm1 --json
  [ "$(res .was)" = '"vm2"' ]; [[ "$(res .dynamic)" == '"172.31.1.16'[0-3]'"' ]]
  [ "$(public vm1)" = "172.31.1.165 static s2" ]
  [[ "$(public vm2)" == "172.31.1.16"[0-3]" dynamic " ]]
  untouched
  settled
}

@test "public: each step is one change at the router: never both addresses, never neither" {
  tenant acme 1 '{}' "$MANY"
  ok instance create acme web1 "${sized[@]}"
  ok apply acme -y
  ok public-address create acme www
  : > "$FAKE_ORDER"; echo "made 10.43.1.11" > "$FAKE_ORDER"
  ok public-address connect acme www web1
  ok public-address disconnect acme www
  [ "$(cat "$FAKE_ORDER")" = "made 10.43.1.11
table 10.43.1.11
table 10.43.1.11" ]
  # the last given back is the last given again
  [ "$(held)" = "172.31.1.161 acme dynamic-web1 10.43.1.11
172.31.1.164 acme www -" ]
  ok public-address remove acme www
  [ "$(held | wc -l)" = 1 ]
  [ "$(yq 'has("public_addresses")' "$F")" = false ]
  settled
}

@test "public: a site with no public block, or a cim from before it: nothing is asked for, said or changed" {
  rm "$FAKE_CIM_DIR/site.json"
  tenant acme 1 '{}' "$MANY"
  local how
  for how in none old; do
    [ "$how" = none ] || { touch "$FAKE_CIM_DIR/old"; }
    ok instance create acme "$how" "${sized[@]}"
    [ "$(N=$how yq '.instances[strenv(N)] | has("public_address")' "$F")" = false ]
    [[ "$output$stderr" != *public* ]]
    ok apply acme -y
    [[ "$output$stderr" != *public* ]]
    : > "$T/cim.log"
    ok plan acme; [[ "$output" == *"no change"* && "$output$stderr" != *public* ]]
    ok instance down acme "$how"; ok instance up acme "$how"
    ok test acme; [[ "$output" != *public* ]]
    ! grep -q 'network address' "$T/cim.log"
    [ "$("$CTM" public-address-pool list --site lab --json)" = "[]" ]
    [ "$("$CTM" public-address list acme --json)" = "[]" ]
    go public-address create acme www --json; refused 1 "site unavailable"
    go instance update acme "$how" --public-address --json; refused 1 "public_address unavailable"
  done
  # the site gets one: what is there has none, and no plan says so
  rm "$FAKE_CIM_DIR/old"; public_site acme=1
  ok plan acme; [[ "$output" == *"no change"* ]]
  [ -z "$(held)" ]
  # until it is asked for, of either kind
  ok instance update acme none --public-address --json
  [ "$(res .changed) $(res .apply)" = "true false" ]
  [ "$(public none)" = "172.31.1.160 dynamic " ]
  ok public-address create acme www; ok public-address connect acme www old
  [ "$(public old)" = "172.31.1.164 static www" ]
  settled
  # taken off, it has none, as before
  ok public-address disconnect acme www
  [ "$(public old)" = "  " ]
  settled
}

@test "public: down gives the dynamic one back, up has one again, a restart keeps it; a static one stays" {
  tenant acme 1 '{}' "$MANY"
  local i
  for i in 1 2; do ok instance create acme "web$i" "${sized[@]}"; done
  ok apply acme -y
  ok public-address create acme www; ok public-address connect acme www web2
  ok instance restart acme web1
  [ "$(public web1)" = "172.31.1.160 dynamic " ]
  ok instance down acme web1 -n
  [[ "$output" == *"public address 172.31.1.160, dynamic, goes back to the pool"* ]]
  [ "$(free)" = "3 3" ]
  ok instance down acme web1; ok instance down acme web2
  [ "$(public web1)|$(public web2)" = "  |172.31.1.164 static www" ]
  [ "$(free)" = "4 3" ]
  settled
  # taken by others meanwhile: it is not started
  tenant beta 2 '{}' "$MANY"
  for i in 1 2 3 4; do ok instance create beta "b$i" "${sized[@]}"; done
  ok apply beta -y
  : > "$T/calls"
  go instance up acme web1 --json
  refused 1 "public_address exhausted"
  [[ "$stderr" == *"web1 is not started"* ]]
  untouched
  [ "$(yq .instances.web1.state "$F")" = stopped ]
  settled
  # one with a static address needs none; one that wants none neither
  ok instance up acme web2
  ok instance remove beta b1; ok apply beta -y
  ok instance up acme web1
  [[ "$(public web1)" == 172.31.1.16?" dynamic " ]]
  settled
  # a guest that does not start: what was taken for it goes back
  ok instance down acme web1
  pve_set '.vms["4300101"].broken = "no"'
  FAKE_PVE_FAIL=start go instance up acme web1 --json
  settled
}

@test "public: an instance removed is closed before it is gone; the next with its private address has nothing of it" {
  tenant acme 1 '{}' "$MANY"
  ok security-group create acme web --rule tcp:22:0.0.0.0/0
  ok instance create acme web1 "${sized[@]}" --security-group web
  ok instance create acme web2 "${sized[@]}"
  ok apply acme -y
  ok public-address create acme www; ok public-address connect acme www web1
  # out of the file, its static address on nothing, its comments kept
  ok instance remove acme web1
  [ "$(yq -o=json -I=0 .public_addresses "$F")" = '{"www":{"address":"172.31.1.164"}}' ]
  # there and open until the apply
  [[ "$(router)" == *"172.31.1.164 10.43.1.11 tcp/22"* ]]
  ok plan acme
  [[ "$output" == *"instance web1"*remove*"its disk goes with it; public address 172.31.1.164, the static www, is on it no more"* ]]
  : > "$FAKE_ORDER"; printf 'made 10.43.1.11\nmade 10.43.1.12\n' > "$FAKE_ORDER"
  ok apply acme -y
  [ "$(sed -n 3,4p "$FAKE_ORDER")" = "table 10.43.1.12
gone 10.43.1.11" ]
  ok instance create acme web3 "${sized[@]}"
  ok apply acme -y
  [ "$(pve '.vms["4300101"].config.name')" = web3.acme ]
  [[ "$(router)" == *"10.43.1.11 -"* && "$(router)" != *"tcp/22"* ]]
  [ "$(held | grep www)" = "172.31.1.164 acme www -" ]
  settled
  # one made again from another image is closed meanwhile, and keeps its address
  local at; at="$(public web3)"
  sed -i '/web3/s/debian-13/debian-13-20261101/' "$F"
  ok apply acme -y
  [ "$(public web3)" = "$at" ]
  settled
}

@test "public: with the pool empty a plan with a new instance is refused; one removed makes room; others go without" {
  tenant beta 2 '{}' "$MANY"; tenant acme 1 '{}' "$MANY"
  local i
  ok instance create acme web1 "${sized[@]}"
  for i in 1 2 3; do ok instance create beta "b$i" "${sized[@]}"; done
  ok apply beta -y; ok apply acme -y
  sed -i '/web1/s/$/\n  web2: {image: debian-13, cores: 1, memory: 512M, disk: 10G, public_address: true}/' "$F"
  : > "$FAKE_ORDER"; cp "$FAKE_PVE_STATE" "$T/was"
  for i in plan apply; do
    go $i acme -y --json; refused 1 "public_address exhausted"
    [[ "$stderr" == *"no dynamic public address is free at lab; nothing is made"* ]]
  done
  cmp "$FAKE_PVE_STATE" "$T/was"; [ ! -s "$FAKE_ORDER" ]
  # its place taken by the one it replaces
  sed -i '/web1/d' "$F"
  printf 'made 10.43.%s\n' 1.11 2.11 2.12 2.13 > "$FAKE_ORDER"
  ok apply acme -y
  [ "$(public web2)" = "172.31.1.163 dynamic " ]
  settled
  # one that is there and wants one goes without: said, and no plan is stopped by it
  ok instance create acme web3 "${sized[@]}" --no-public-address
  ok apply acme -y
  go instance update acme web3 --public-address --json; refused 1 "public_address exhausted"
  [ "$(yq '.instances.web3 | has("public_address")' "$F")" = false ]
  sed -i '/web3/s/}/, public_address: true}/' "$F"
  ok plan acme; [[ "$output" == *"no change"* && "$stderr" == *"web3 is to have a dynamic public address, and none is free"* ]]
  go test acme; [ "$status" -eq 1 ]
  ok instance down beta b1
  ok plan acme; [[ "$output" == *"public-address web3"*create* ]]
  ok apply acme -y
  settled
}

@test "public: security groups: rules changed at once for all who have it; none is closed; one in use stays" {
  tenant acme 1 '{}' "$MANY"
  ok security-group create acme web --rule tcp:443:0.0.0.0/0 --rule tcp:443:172.31.3.0/24 --rule icmp:172.31.3.0/24 --json
  [ "$(res .rules)" = 2 ]
  ok security-group create acme none
  local i
  for i in 1 2; do ok instance create acme "web$i" "${sized[@]}" --security-group web; done
  ok instance create acme db1 "${sized[@]}"
  ok apply acme -y
  [ "$(router | cut -d' ' -f2,3)" = "10.43.1.11 tcp/443<-0.0.0.0/0,172.31.3.0/24,icmp<-172.31.3.0/24
10.43.1.12 tcp/443<-0.0.0.0/0,172.31.3.0/24,icmp<-172.31.3.0/24
10.43.1.13 -" ]
  : > "$T/calls"
  # they overlap, and cim takes them
  ok security-group update acme web --rule tcp:8000-8100:0.0.0.0/0 --rule tcp:8080:172.31.3.0/24 --json
  [ "$(res .changed)" = true ]
  [ "$(router | grep -c 'tcp/8000-8100<-0.0.0.0/0,tcp/8080<-172.31.3.0/24$')" = 2 ]
  settled
  ok security-group update acme web --rule tcp:8000-8100:0.0.0.0/0 --rule tcp:8080:172.31.3.0/24 --json
  [ "$(res .changed)" = false ]
  ok instance update acme db1 --security-group web --security-group none --json
  [ "$(router | grep -c 'tcp/8000')" = 3 ]
  ok security-group list acme --json
  [ "$(yq -p=json -o=json -I=0 '.[0]' <<< "$output")" = '{"name":"web","rules":["tcp:8000-8100:0.0.0.0/0","tcp:8080:172.31.3.0/24"],"instances":["db1","web1","web2"],"site":"lab"}' ] \
    || [ "$(yq -p=json -o=json -I=0 '.[0].instances | length' <<< "$output")" = 3 ]
  go security-group remove acme web --json; refused 1 "name used"
  # what a VM's groups let in together, each once; nothing with no group, or one with no rules
  opens() { "$CTM" instance show acme "$1" --json | yq -p=json -o=json -I=0 .open; }
  ok security-group create acme ssh --rule tcp:22:172.31.3.0/24 --rule tcp:8080:172.31.3.0/24
  ok instance update acme db1 --security-group ssh --security-group web
  [ "$(opens db1 | yq -p=json -o=json -I=0 'sort')" = '["tcp:22:172.31.3.0/24","tcp:8000-8100:0.0.0.0/0","tcp:8080:172.31.3.0/24"]' ]
  ok instance update acme db1 --security-group none
  [ "$(opens db1)" = "[]" ]
  ok instance update acme db1 --no-security-groups
  [ "$(opens db1)" = "[]" ]
  [ "$(router | grep -c -- '-$')" = 1 ]
  ok security-group update acme web --no-rules
  [ "$(router | grep -c -- ' -$')" = 3 ]
  untouched
  ok security-group remove acme none
  settled
  # what is wrong with a rule names it, and nothing is changed
  cp "$F" "$T/was"
  local bad
  for bad in tcp:0:0.0.0.0/0 tcp:9-1:0.0.0.0/0 tcp:443 tcp:443:10.0.0.1/8 tcp:443:example.com sctp:1:0.0.0.0/0 'icmp:8:0.0.0.0/0' tcp:443:::/0 'tcp:443:0.0.0.0/0}'; do
    go security-group update acme web --rule "$bad" --json; refused 64 "rule invalid"
  done
  go security-group update acme web --json; refused 64 "rule required"
  go security-group update acme nope --no-rules --json; refused 1 "name unknown"
  go security-group create acme web --json; refused 73 "name taken"
  go security-group create acme Web --json; refused 64 "name invalid"
  go instance update acme db1 --security-group nope --json; refused 1 "security_group unknown"
  go instance create acme db2 "${sized[@]}" --security-group nope --json; refused 1 "security_group unknown"
  cmp "$F" "$T/was"
}

@test "public: the files by hand: the plan says it, an apply without OpenTofu does it" {
  tenant acme 1 '{}' "$MANY"
  ok instance create acme web1 "${sized[@]}"
  ok apply acme -y
  printf '%s\n' '# mine' 'security_groups:' '  web: [{protocol: tcp, port: 80, from: [172.31.3.0/24, 172.31.1.0/24]}]' >> "$F"
  sed -i '/web1/s/}/, security_groups: [web]}/' "$F"
  ok plan acme --json
  [ "$(grep '"item"' <<< "$output" | yq -p=json -o=json -I=0 '[.item, .change, .detail]')" = '["public-address web1","update","172.31.1.160, dynamic; open: tcp:80:172.31.3.0/24, tcp:80:172.31.1.0/24"]' ]
  local id; id="$(res .plan | tr -d '"')"
  [ "$(router | cut -d' ' -f3)" = - ]
  : > "$FAKE_TOFU_LOG"
  ok apply acme -y --plan "$id"
  ! grep -q ' apply ' "$FAKE_TOFU_LOG"
  [ "$(router | cut -d' ' -f3)" = "tcp/80<-172.31.3.0/24,172.31.1.0/24" ]
  settled
  # what cim has is part of the id
  sed -i '/web1/s/, security_groups: \[web\]//' "$F"
  ok plan acme --json; id="$(res .plan | tr -d '"')"
  echo '{"addresses": {}}' | cim network address set acme --site lab
  go apply acme -y --plan "$id" --json; refused 75 "plan stale"
  ok apply acme -y
  settled
  grep -qx '# mine' "$F"
}

@test "public: a tenant names nothing that is another's, and none is said" {
  tenant acme 1 '{}' "$MANY"; tenant beta 2 '{}' "$MANY"
  ok instance create acme web1 "${sized[@]}"; ok apply acme -y
  ok instance create beta secretvm "${sized[@]}"; ok apply beta -y
  ok public-address create beta secret; ok public-address connect beta secret secretvm
  go public-address connect acme secret web1 --json; refused 1 "name unknown"
  go public-address remove acme secret --json; refused 1 "name unknown"
  go public-address disconnect acme secret --json; refused 1 "name unknown"
  ok public-address create acme secret2
  go public-address connect acme secret2 secretvm --json; refused 1 "instance unknown"
  for k in ../beta 'a b' dynamic-secretvm 'x"y' 'web1;id'; do go public-address create acme "$k" --json; refused 64 "name invalid"; done
  # by hand: cim refuses, and whose it is is not said
  yq -i '.public_addresses.mine = {"address": "172.31.1.164", "instance": "web1"}' "$F"
  go apply acme -y --json; refused 1 "public_address refused"
  [[ "$stderr" == *"172.31.1.164"* && "$output$stderr" != *beta* && "$output$stderr" != *secretvm* ]]
  [ "$(router | grep 172.31.1.164)" = "172.31.1.164 10.43.2.11 -" ]
  [ "$(held | grep -c ' acme ')" = 2 ]
  yq -i 'del(.public_addresses.mine)' "$F"
  ok public-address list acme --json; [[ "$output" != *secretvm* && "$output" != *'"secret"'* ]]
  settled
}

@test "public: the quota of static ones; a site's own leaves it to tenant.yml's; what is wrong is said" {
  tenant acme 1 '{}'
  ok instance create acme web1 "${sized[@]}"; ok apply acme -y
  ok public-address create acme a
  go public-address create acme b --json; refused 64 "name invalid"
  [[ "$stderr" == *"over the quota at lab: public_addresses: 2 asked for, the quota is 1"* ]]
  [ "$(held | wc -l)" = 2 ]
  go public-address create acme a --json; refused 73 "name taken"
  ok update acme --public-addresses 2
  grep -q 'disk: 20G, public_addresses: 2}' "$ANFS_CTM_TENANTS_DIR/lab/acme/tenant.yml"
  yq -i '.quota = {"instances": 2, "cores": 4, "memory": "2G", "disk": "40G"}' "$F"
  ok public-address create acme b
  ok show acme --json
  [ "$(yq -p=json -o=json -I=0 '.quota[] | select(.name == "public_addresses") | [.used, .limit]' <<< "$output")" = '["2","2"]' ]
  go update acme --site lab --public-addresses 1 --json; refused 64 "public_addresses invalid"
  go update acme --public-addresses x --json; refused 64 "public_addresses invalid"
  ok create lab/gamma --site lab --public-addresses 3
  [ "$(yq .quota.public_addresses "$ANFS_CTM_TENANTS_DIR/lab/gamma/tenant.yml")" = 3 ]
  # connect: one static one an instance, another refused
  ok public-address connect acme a web1; ok public-address connect acme a web1 --json; [ "$(res .changed)" = false ]
  go public-address connect acme b web1 --json; refused 73 "instance taken"
  go public-address remove acme a --json; refused 1 "name used"
  # the quota was changed by hand
  ok apply acme -y
  settled
}

@test "public: two tenants at once never get one address; another cim at work is waited for" {
  tenant acme 1 '{}' "$MANY"; tenant beta 2 '{}' "$MANY"
  "$CTM" -q apply acme -y; "$CTM" -q apply beta -y
  echo 0.3 > "$FAKE_CIM_DIR/slow"
  local i pids=()
  for i in 1 2 3; do
    ( until "$CTM" public-address create acme "a$i" --json > "$T/a$i" 2>&1; do grep -q 'another ctm' "$T/a$i" || exit 1; done ) & pids+=($!)
    ( until "$CTM" public-address create beta "b$i" --json > "$T/b$i" 2>&1; do grep -q 'another ctm' "$T/b$i" || exit 1; done ) & pids+=($!)
  done
  local ok=0
  for i in "${pids[@]}"; do ! wait "$i" || ok=$((ok + 1)); done
  cat "$T"/a? "$T"/b?; held
  # four there are, and each is one tenant's
  [ "$ok" = 4 ]
  [ "$(cat "$T"/a? "$T"/b? | grep -c exhausted)" = 2 ]
  [ "$(held | cut -d' ' -f1 | sort -u | wc -l)" = 4 ]
  [ "$(yq '.public_addresses[].address' "$ANFS_CTM_TENANTS_DIR"/lab/*/lab.yml | grep 172 | sort -u | wc -l)" = 4 ]
  rm "$FAKE_CIM_DIR/slow"
  # one that does not end: 75, nothing done
  cp "$F" "$T/was"; echo 99 > "$FAKE_CIM_DIR/busy"
  export _CTM_CIM_WAIT=1
  local n; n="$(yq '.public_addresses | keys | .[0]' "$F")"
  go public-address remove acme "$n" --json; refused 75 "public_address locked"
  cmp "$F" "$T/was"
  [ ! -e "$STATE/sites/lab/lab/acme/public.pending" ]
  # so is the timer's run, which holds the routers' lock alone
  echo 1 > "$FAKE_CIM_DIR/busy"; touch "$FAKE_CIM_DIR/timer"
  _CTM_CIM_WAIT=5 ok public-address remove acme "$n"
}

@test "public: a new tenant has no leg yet: its instance is made, and has its address once it has" {
  public_site beta=2
  tenant acme 1 '{}' "$MANY"
  ok instance create acme web1 "${sized[@]}"
  ok apply acme -y
  [[ "$stderr" == *"web1 has no public address yet: lab's router has no leg for acme"* ]]
  [ -z "$(held)" ]; [ "$(pve '.vms["4300101"].status')" = running ]
  go public-address create acme www --json; refused 1 "public_address refused"
  [ "$("$CTM" public-address list acme --json | yq -p=json -o=json -I=0 '[.[0].instance, .[0].status]')" = '["web1","pending"]' ]
  public_site acme=1 beta=2
  ok plan acme; [[ "$output" == *"public-address web1"*create*"a dynamic one"* ]]
  ok apply acme -y
  [ "$(public web1)" = "172.31.1.160 dynamic " ]
  settled
}

@test "public: a router that does not take it: said, kept, failed until the next run has given it" {
  tenant acme 1 '{}' "$MANY"
  ok security-group create acme web --rule tcp:22:0.0.0.0/0
  ok instance create acme web1 "${sized[@]}" --security-group web; ok instance create acme web2 "${sized[@]}"
  ok apply acme -y
  ok public-address create acme www
  touch "$FAKE_CIM_DIR/down"
  # an instance is not destroyed while what is open to it is not closed
  cp "$F" "$T/f"
  ok instance remove acme web1
  go apply acme -y --json; refused 1 "public_address unconfirmed"
  [[ "$stderr" == *"no instance is touched"* ]]
  [ "$(pve '.vms["4300101"].status')" = running ]
  status_is failed
  cp "$T/f" "$F"
  rm "$FAKE_CIM_DIR/down"; ok apply acme -y; settled
  # each thing done at once: the file has what cim keeps
  touch "$FAKE_CIM_DIR/down"
  go public-address connect acme www web1 --json; refused 1 "public_address unconfirmed"
  [ "$(yq .public_addresses.www.instance "$F")" = web1 ]
  status_is failed
  go test acme; [ "$status" -eq 1 ]
  ok plan acme; [[ "$output" == *"public-addresses"*run* || "$output" == *"public-address web1"* ]]
  rm "$FAKE_CIM_DIR/down"
  ok apply acme -y
  [[ "$(router)" == *"172.31.1.164 10.43.1.11 tcp/22<-0.0.0.0/0"* && "$(router | wc -l)" = 2 ]]
  settled
  touch "$FAKE_CIM_DIR/down"
  go security-group update acme web --no-rules --json; refused 1 "public_address unconfirmed"
  [ "$(yq '.security_groups.web | length' "$F")" = 0 ]
  go instance down acme web2 --json; refused 1 "public_address unconfirmed"
  [[ "$stderr" == *"web2 is stopped"* ]]
  [ "$(pve '.vms["4300102"].status')" = stopped ]; [ "$(yq .instances.web2.state "$F")" = stopped ]
  rm "$FAKE_CIM_DIR/down"
  ok apply acme -y
  [ "$(router)" = "172.31.1.164 10.43.1.11 -" ]
  settled
}

@test "public: one given back while a router may still have it open is closed there first" {
  tenant acme 1 '{}' "$MANY"
  ok security-group create acme web --rule tcp:22:0.0.0.0/0
  ok instance create acme web1 "${sized[@]}" --security-group web
  ok apply acme -y
  ok public-address create acme www; ok public-address connect acme www web1
  touch "$FAKE_CIM_DIR/down"
  go public-address disconnect acme www --json; refused 1 "public_address unconfirmed"
  [[ "$(router)" == "172.31.1.164 10.43.1.11 tcp/22"* ]]
  go public-address remove acme www --json; refused 1 "public_address unconfirmed"
  [[ "$(held)" == *"172.31.1.164 acme www"* ]]; [ "$(yq '.public_addresses | has("www")' "$F")" = true ]
  rm "$FAKE_CIM_DIR/down"
  ok public-address remove acme www
  [[ "$(router)" != *172.31.1.164* && "$(held)" != *www* ]]
  # the rest is the next apply's
  status_is failed
  ok apply acme -y
  settled
}

@test "public: an apply that stops half way leaves nothing open that is not in the files, and the next mends it" {
  tenant acme 1 '{}' "$MANY"
  ok security-group create acme web --rule tcp:22:0.0.0.0/0
  ok instance create acme web1 "${sized[@]}" --security-group web
  ok apply acme -y
  ok instance create acme web2 "${sized[@]}" --security-group web
  ok instance remove acme web1
  FAKE_TOFU_FAIL=apply go apply acme -y; [ "$status" -eq 1 ]
  [ -z "$(router)" ]
  status_is failed
  # killed in the middle: the same
  export FAKE_TOFU_WAIT="$T/wait"
  "$CTM" apply acme -y > "$T/out" 2>&1 3>&- & local p=$!
  until_ok test -e "$T/wait.on"
  [ -z "$(router)" ]
  status_is applying
  local kids; kids="$(pgrep -P "$p" || true)"
  # its own processes, by id
  # shellcheck disable=SC2086
  kill -9 "$p" $kids 2>/dev/null || true
  unset FAKE_TOFU_WAIT
  until_ok status_is failed
  ok apply acme -y
  [ "$(router | cut -d' ' -f2,3)" = "10.43.1.12 tcp/22<-0.0.0.0/0" ]
  settled
}

@test "public: destroy gives all of it back first; the other tenant's stay" {
  tenant acme 1 '{}' "$MANY"; tenant beta 2 '{}' "$MANY"
  local t
  for t in acme beta; do
    ok instance create "$t" web1 "${sized[@]}"; ok apply "$t" -y; ok public-address create "$t" www
  done
  ok public-address connect acme www web1
  touch "$FAKE_CIM_DIR/down"
  typed acme destroy acme; echo "$output"
  [ "$status" -eq 1 ]; [[ "$output" == *"nothing is destroyed"* ]]
  [ "$(pve '.vms["4300101"].status')" = running ]
  rm "$FAKE_CIM_DIR/down"
  # its leg out of the router already, as ctm says to
  public_site beta=2
  typed acme destroy acme; echo "$output"
  [ "$status" -eq 0 ]
  [ "$(held | cut -d' ' -f2 | sort -u)" = beta ]
  order_ok
}

@test "public: from a machine made anew: the static address of the file is taken again" {
  tenant acme 1 '{}' "$MANY"
  ok instance create acme web1 "${sized[@]}"; ok apply acme -y
  ok public-address create acme a; ok public-address create acme b
  ok public-address connect acme b web1
  rm "$FAKE_CIM_DIR/public.json" "$FAKE_CIM_DIR/router"
  go test acme; [ "$status" -eq 1 ]
  ok plan acme; [[ "$output" == *"static-address b"*create*172.31.1.165* && "$output" == *"public-address web1"*create* ]]
  ok apply acme -y
  [ "$(held)" = "172.31.1.164 acme a -
172.31.1.165 acme b 10.43.1.11" ]
  settled
}

@test "public: the files that are wrong are all said" {
  tenant acme 1 '{}' "$MANY"
  cat > "$F" <<'Y'
instances:
  web1: {image: debian-13, cores: 1, memory: 512M, disk: 10G, public_address: yes please, security_groups: [nope]}
security_groups:
  web: [{protocol: tcp, port: 443}, {protocol: icmp, port: 1, from: [0.0.0.0/0]}]
  ssh: {port: 22}
public_addresses:
  a: {instance: web1}
  dynamic-web1: {address: 172.31.1.164}
  c: {address: 172.31.1.165, instance: web9, to: x}
Y
  go validate acme; [ "$status" -eq 1 ]
  for w in 'web1.public_address: "yes please" is not true or false' 'web1.security_groups: there is no group "nope"' 'security_groups.web: rule 1: from says who may' \
    'rule 2: icmp (ping) has no port' 'security_groups.ssh: a list of rules' 'public_addresses.a.address: null is not an address' 'does not begin dynamic-' \
    'public_addresses.c.instance: there is no instance "web9"' 'public_addresses.c.to: not a key'; do
    [[ "$output" == *"$w"* ]] || { echo "not said: $w"; false; }
  done
}

# --- By the door ---------------------------------------------------------------------------------

# Usage: ask <method> <params, JSON>: ctm's answer into output
ask() {
  run python3 - "$T/run/anfs/sockets/ctm.sock" "ctm.$1" "$2" <<'P'
import json, socket, sys
s = socket.socket(socket.AF_UNIX); s.settimeout(90); s.connect(sys.argv[1])
s.sendall((json.dumps({"jsonrpc": "2.0", "id": 1, "method": sys.argv[2], "params": json.loads(sys.argv[3])}) + "\n").encode()); s.shutdown(socket.SHUT_WR)
while b := s.recv(65536):
    sys.stdout.write(b.decode())
P
  echo "$1 $2: $output"
  # what it says of its steps left out
  output="$(yq -p=json -o=json -I=0 '.result |= ((select(tag == "!!seq") | .[] | select(has("result")) | .result) // .)' <<< "$output")"
}
said() { [ "$(yq -p=json -o=json -I=0 "$1" <<< "$output")" = "$2" ] || { echo "$1: $(yq -p=json -o=json -I=0 "$1" <<< "$output"), not $2"; false; }; }
wrong() { [ "$(yq -p=json -oy '(.error.data | select(has("field")) | .field + " " + .code) // (.error.message | from_json | .field + " " + .code)' <<< "$output")" = "$1" ]; }

@test "public: by the door, as ctm help public-door says" {
  tenant acme 1 '{}' "$MANY"
  "$CTM" __door > "$T/door.log" 2>&1 3>&- & DOOR_PID=$!
  local sock="$T/run/anfs/sockets/ctm.sock" t='"tenant": "lab/acme"' vm='"image": "debian-13", "cores": 1, "memory": "512M", "disk": "10G", "tenant_keys": true'
  until_ok python3 -IB "$PKG/home/.local/lib/anfs/tools/ctm/sh/door.py" ask "$sock"
  ask public_address_pool.list '{"site": "lab"}'
  said .result '[{"pool":"dynamic","total":4,"free":4},{"pool":"static","total":4,"free":4}]'
  ask security_group.create "{$t, \"name\": \"web\", \"rule\": [\"tcp:443:0.0.0.0/0\", \"tcp:22:172.31.3.0/24\"]}"
  said .result.rules 2
  ask instance.create "{$t, \"name\": \"web1\", $vm, \"security_group\": [\"web\"]}"; said '.error' null
  ask instance.create "{$t, \"name\": \"web2\", $vm, \"no_public_address\": true}"; said '.error' null
  ok apply acme -y
  ask instance.list "{$t}"
  said '[.result[] | [.name, .public_address, .public_address_kind, .public_address_name, .dynamic_address, .security_groups, .open]]' \
    '[["web1","172.31.1.160","dynamic",null,true,["web"],["tcp:443:0.0.0.0/0","tcp:22:172.31.3.0/24"]],["web2",null,null,null,false,[],[]]]'
  ask public_address.create "{$t, \"name\": \"www\"}"
  said .result '{"tenant":"lab/acme","site":"lab","name":"www","address":"172.31.1.164","instance":null,"status":"held"}'
  ask public_address.connect "{$t, \"name\": \"www\", \"instance\": \"web2\"}"
  said .result '{"tenant":"lab/acme","site":"lab","name":"www","address":"172.31.1.164","instance":"web2","was":null,"dynamic":null,"changed":true,"made":true}'
  ask public_address.connect "{$t, \"name\": \"www\", \"instance\": \"web1\"}"
  said '[.result.was, .result.dynamic]' '["web2",null]'
  ask public_address.list "{$t}"
  said .result '[{"address":"172.31.1.164","name":"www","kind":"static","instance":"web1","status":"attached","site":"lab"}]'
  ask instance.show "{$t, \"name\": \"web1\"}"
  said '.result | [.public_address, .public_address_kind, .public_address_name, .dynamic_address, .security_groups, .open]' '["172.31.1.164","static","www",true,["web"],["tcp:443:0.0.0.0/0","tcp:22:172.31.3.0/24"]]'
  ask public_address.disconnect "{$t, \"name\": \"www\"}"
  said '[.result.was, .result.instance, .result.changed]' '["web1",null,true]'
  [[ "$(public web1)" == 172.31.1.16[0-3]" dynamic " ]]
  ask instance.update "{$t, \"name\": \"web2\", \"public_address\": true, \"security_group\": [\"web\"]}"; said .result.apply false
  ask instance.update "{$t, \"name\": \"web2\", \"no_public_address\": true, \"no_security_groups\": true}"; said .result.apply false
  ask security_group.update "{$t, \"name\": \"web\", \"no_rules\": true}"; said .result.changed true
  ask security_group.list "{$t}"; said .result '[{"name":"web","rules":[],"instances":["web1"],"site":"lab"}]'
  ask security_group.remove "{$t, \"name\": \"web\"}"; wrong "name used"
  ask security_group.update "{$t, \"name\": \"web\", \"rule\": [\"tcp:x\"]}"; wrong "rule invalid"
  ask public_address.connect "{$t, \"name\": \"nope\", \"instance\": \"web1\"}"; wrong "name unknown"
  ask public_address.create "{$t, \"name\": \"dynamic-web2\"}"; wrong "name invalid"
  ask public_address.remove "{$t, \"name\": \"www\"}"; said .result.state '"removed"'
  ask public_address.remove "{$t, \"name\": \"www\"}"; wrong "name unknown"
  ask tenant.show "{$t}"; said '[.result.quota[] | select(.name == "public_addresses") | [.used, .limit]]' '[["0","6"]]'
  settled
}
