#!/usr/bin/env bats
# ctm against stand-ins for cim, OpenTofu and Proxmox's API (helper.bash).
#   packages/cloud-tenant-manager/tests/linux/run bats

bats_require_minimum_version 1.5.0
load helper
setup() { ctm_setup; }
teardown() { ctm_teardown; }

# --- the files, the quota ---

@test "create: two files with the next number, the quota and the key; ctm then plans it" {
  echo "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGV4YW1wbGVleGFtcGxlZXhhbXBsZWV4YW1wbGVleGFt op" > "$T/id.pub"
  run "$CTM" create lab/acme --site lab --ssh-key "$T/id.pub" --memory 2G
  [ "$status" -eq 0 ]
  [ "$(yq -r '.number' "$ANFS_CTM_TENANTS_DIR/lab/acme/tenant.yml")" = 1 ]
  [ "$(yq -r '.quota.memory' "$ANFS_CTM_TENANTS_DIR/lab/acme/tenant.yml")" = 2G ]
  run "$CTM" create lab/beta --site lab
  [ "$(yq -r '.number' "$ANFS_CTM_TENANTS_DIR/lab/beta/tenant.yml")" = 2 ]
  run "$CTM" validate acme
  [ "$status" -eq 0 ]
  run "$CTM" plan acme
  [ "$status" -eq 0 ]
  [[ "$output" == *"pool"*create*"ctm/acme"* ]]
  # beta has no key, and may: its instances say who logs in
  run "$CTM" plan beta
  [ "$status" -eq 0 ]
}

@test "create: refuses a name in use, a private key (never quoted), a number used before" {
  tenant acme 7
  run "$CTM" create prod/acme --site lab
  [ "$status" -eq 73 ]
  printf -- '-----BEGIN OPENSSH PRIVATE KEY-----\n%s\n' "$SECRET" > "$T/id"
  run "$CTM" create lab/beta --site lab --ssh-key "$T/id"
  [ "$status" -eq 1 ]
  [[ "$output" != *BEGIN* ]]
  mkdir -p "$STATE"; echo "9 lab/gone" > "$STATE/numbers"
  run "$CTM" create lab/beta --site lab
  [ "$(yq -r '.number' "$ANFS_CTM_TENANTS_DIR/lab/beta/tenant.yml")" = 10 ]
  tenant delta 9
  run "$CTM" plan delta
  [ "$status" -eq 1 ]
  [[ "$output" == *"number: 9 was lab/gone's"* ]]
}

@test "quota: over it is refused with the numbers, before the site or tofu is asked" {
  tenant acme 1 '{web1: {image: debian-13, cores: 1, memory: 512M, disk: 10G}, web2: {image: debian-13, cores: 2, memory: 1G, disk: 10G}}'
  for c in plan "apply -y"; do
    # shellcheck disable=SC2086
    run "$CTM" ${c%% *} acme $([[ $c == *-y ]] && echo -y)
    [ "$status" -eq 1 ]
    [[ "$output" == *"cores: 3 asked for by 2 instances, the quota is 2"* ]]
    [[ "$output" == *"memory: 1536M asked for by 2 instances, the quota is 1G"* ]]
    [[ "$output" != *"disk:"* ]]
  done
  [ ! -s "$T/cim.log" ]
  [ ! -s "$FAKE_TOFU_LOG" ]
}

@test "quota: each site has it by itself; a site's own takes its place there" {
  tenant acme 1
  local d="$ANFS_CTM_TENANTS_DIR/lab/acme"
  yq -i '.sites = ["lab", "sin"]' "$d/tenant.yml"
  # as much again at another site: 2 cores and 1G at each are within 2 and 1G
  printf 'instances: {a: {image: debian-13, cores: 2, memory: 1G, disk: 20G}}\n' > "$d/sin.yml"
  run "$CTM" validate acme; echo "$output"; [ "$status" -eq 0 ]
  run "$CTM" show acme --site lab --json
  [ "$(yq -p=json -o=json -I=0 '.quota[] | select(.name == "cores") | [.used, .limit]' <<< "$output")" = '["1","2"]' ]
  run "$CTM" show acme --site sin --json
  [ "$(yq -p=json -o=json -I=0 '.quota[] | select(.name == "cores") | [.used, .limit]' <<< "$output")" = '["2","2"]' ]
  # over it at one: that site is named, and the other goes on
  yq -i '.instances.b = {"image": "debian-13", "cores": 1, "memory": "256M", "disk": "3G"}' "$d/sin.yml"
  run "$CTM" validate acme; echo "$output"; [ "$status" -eq 1 ]
  [[ "$output" == *"over the quota at sin: cores: 3 asked for by 2 instances, the quota is 2"* && "$output" != *"at lab"* ]]
  run "$CTM" plan acme --site sin; [ "$status" -eq 1 ]
  [[ "$output" == *"over the quota at sin: disk: 23G"* ]]
  # of cim, how many images it has is all that was asked (ctm show)
  run ! grep -vx 'cluster offer --site [a-z]* --only images' "$T/cim.log"
  run "$CTM" plan acme --site lab; echo "$output"; [ "$status" -eq 0 ]
  # its own, larger there and there alone
  yq -i '.quota = {"instances": 4, "cores": 4, "memory": "4G", "disk": "40G"}' "$d/sin.yml"
  run "$CTM" validate acme; [ "$status" -eq 0 ]
  run "$CTM" show acme --site sin --json
  [ "$(yq -p=json -o=json -I=0 '.quota[] | select(.name == "cores") | [.used, .limit]' <<< "$output")" = '["3","4"]' ]
  run "$CTM" show acme --site lab --json
  [ "$(yq -p=json -oy '.quota[] | select(.name == "cores") | .limit' <<< "$output")" = 2 ]
  # smaller there, and all of it has to be said
  yq -i '.quota.cores = 1' "$d/sin.yml"
  run "$CTM" validate acme; [ "$status" -eq 1 ]
  [[ "$output" == *"over the quota at sin: cores: 3 asked for by 2 instances, the quota is 1"* ]]
  yq -i 'del(.quota.disk)' "$d/sin.yml"
  run "$CTM" validate acme; [ "$status" -eq 1 ]
  [[ "$output" == *"quota.disk: not said"* ]]
}

@test "quota: the site's own is what an instance is made and tested against" {
  tenant acme 1
  yq -i '.quota = {"instances": 1, "cores": 1, "memory": "512M", "disk": "10G"}' "$ANFS_CTM_TENANTS_DIR/lab/acme/lab.yml"
  run "$CTM" instance create acme web2 --image debian-13 --cores 1 --memory 256M --disk 5G --tenant-keys
  [ "$status" -ne 0 ]
  [[ "$output" == *"over the quota at lab: "*"the quota is 1"* ]]
  "$CTM" apply acme -y
  run "$CTM" test acme
  [ "$status" -eq 0 ]
  [[ "$output" == *"quota memory"*ok*"512M of 512M"* ]]
}

@test "files: what is wrong is all said at once, each with its file" {
  tenant acme 1 '{Web: {}, web1: {image: debian-13, cores: "1", memory: 512, disk: 1G, gpu: 1}}'
  yq -i '.number = 300 | .extra = 1' "$ANFS_CTM_TENANTS_DIR/lab/acme/tenant.yml"
  run "$CTM" validate acme
  [ "$status" -eq 1 ]
  [[ "$output" == *"300 is not 1 to 254"* && "$output" == *"extra: not a key"* && "$output" == *"instances.Web"* ]]
  [[ "$output" == *'"1" is not a whole number'* && "$output" == *"512 is not a size"* && "$output" == *"1G is less than 3G"* && "$output" == *"web1.gpu"* ]]
  echo "a: [" > "$ANFS_CTM_TENANTS_DIR/lab/acme/lab.yml"
  run "$CTM" plan acme
  [ "$status" -eq 1 ]
  [[ "$output" == *"lab/acme/lab.yml: "* ]]
}

@test "numbers: one number or one name for two tenants is refused" {
  tenant acme 1; tenant beta 1
  run "$CTM" plan beta
  [ "$status" -eq 1 ]
  [[ "$output" == *"number: 1 is lab/acme's already"* ]]
  mkdir -p "$ANFS_CTM_TENANTS_DIR/prod"
  cp -R "$ANFS_CTM_TENANTS_DIR/lab/acme" "$ANFS_CTM_TENANTS_DIR/prod/acme"
  run "$CTM" plan lab/acme
  [[ "$output" == *"name: acme is prod/acme's already"* ]]
  run "$CTM" plan acme
  [[ "$output" == *"more than one environment"* ]]
}

# --- the offer ---

@test "offer: an item ctm needs that is not ok stops the plan; front_door and s3 do not" {
  tenant acme 1
  for k in api account zone range mtu cpu images storage vxlan; do
    cp "$FAKE_OFFER" "$T/was"
    offer ".$k.ok = false | .$k.why = \"no $k today\""
    run "$CTM" plan acme
    [ "$status" -eq 1 ]
    [[ "$output" == *"lab does not offer $k: no $k today"* ]]
    cp "$T/was" "$FAKE_OFFER"
  done
  [ ! -s "$FAKE_TOFU_LOG" ]
  run "$CTM" plan acme
  [ "$status" -eq 0 ]
}

@test "offer: the range numbers the site; one that gives no number is refused" {
  tenant acme 1
  offer '.range.cidr = "10.0.0.0/16"'
  run "$CTM" plan acme
  [ "$status" -eq 1 ]
  [[ "$output" == *"10.0.0.0/16: ctm numbers a site by its range's second octet"* ]]
  offer '.range.cidr = "10.7.0.0/16"'
  run "$CTM" plan acme
  [ "$status" -eq 0 ]
  [[ "$output" == *"VM 700101"* && "$output" == *"cidr: 10.7.1.0/24"* ]]
}

@test "offer: the image by its name, or the newest without the date; one not offered is refused" {
  tenant acme 1
  run "$CTM" plan acme
  M="$XDG_CACHE_HOME/anfs/tools/ctm/sites/lab/lab/acme/model.json"
  [ "$(yq -r '.instances.web1.image' "$M")" = "nas-images:import/debian-13-20261217.qcow2" ]
  tenant acme 1 '{web1: {image: debian-13-20261101, cores: 1, memory: 512M, disk: 10G}}'
  run "$CTM" plan acme
  [ "$(yq -r '.instances.web1.image' "$M")" = "nas-images:import/debian-13-20261101.qcow2" ]
  tenant acme 1 '{web1: {image: debian, cores: 1, memory: 512M, disk: 10G}}'
  run "$CTM" plan acme
  [ "$status" -eq 1 ]
  [[ "$output" == *"lab does not offer debian (it offers debian-13-20261101, debian-13-20261217)"* ]]
}

@test "token: ctm's own alone; another's file is refused" {
  tenant acme 1
  echo "cim@pve!cim=$SECRET" > "$T/ctm-api-token"
  run "$CTM" plan acme
  [ "$status" -eq 1 ]
  [[ "$output" == *"does not hold ctm@pve!ctm's token"* ]]
  no_secret
}

# --- plan and apply ---

@test "plan: rows, the leg, and nothing changed in the cluster or ctm's records" {
  tenant acme 1
  cp "$FAKE_PVE_STATE" "$T/was"
  run "$CTM" plan acme
  [ "$status" -eq 0 ]
  [[ "$output" == *"instance web1"*"VM 4300101 on pve3: 1 cores, 512M, 10G"* ]]
  [[ "$output" == *"    - {name: acme, bridge: t430011, cidr: 10.43.1.0/24, vip: 1, first: 2}"* ]]
  [[ "${lines[-1]}" =~ ^"next: ctm apply lab/acme --plan "[0-9a-f]{32}$ ]]
  cmp "$FAKE_PVE_STATE" "$T/was"
  [ ! -e "$STATE/numbers" ]
  [ ! -e "$STATE/sites/lab/lab/acme/record" ]
  run "$CTM" list
  [[ "$output" == lab/acme$'\t'pending$'\t'1$'\t'lab ]]
  run "$CTM" apply acme -n --json
  [ "$status" -eq 0 ]
  while IFS= read -r l; do yq -p=json -e '.' <<< "$l" >/dev/null; done <<< "$output"
}

@test "apply: made, tested, and a second plan and apply change nothing" {
  tenant acme 1
  run "$CTM" apply acme </dev/null
  [ "$status" -eq 77 ]
  run "$CTM" apply acme -y
  [ "$status" -eq 0 ]
  [ "$(pve '.vms["4300101"].pool')" = ctm/acme ]
  [ "$(pve '.vnets.t430011.def.tag')" = 430011 ]
  run "$CTM" list
  [[ "$output" == lab/acme$'\t'ok$'\t'1$'\t'lab ]]
  run "$CTM" test acme
  [ "$status" -eq 0 ]
  [[ "$output" == *"quota memory"*ok*"512M of 1024M"* ]]
  cp "$FAKE_PVE_STATE" "$T/was"
  run "$CTM" plan acme
  [ "$status" -eq 0 ]
  [[ "$output" == *"as its files say: no change"* && "$output" != *create* ]]
  run "$CTM" apply acme
  [ "$status" -eq 0 ]
  cmp "$FAKE_PVE_STATE" "$T/was"
  run "$CTM" show acme --json
  [ "$(yq -p=json '.instances[0].address' <<< "$output")" = 10.43.1.11 ]
  [ "$(yq -p=json '.leg' <<< "$output")" = "{name: acme, bridge: t430011, cidr: 10.43.1.0/24, vip: 1, first: 2}" ]
}

@test "show: the status is list's: pending, ok, changed, invalid" {
  shown() { run "$CTM" show acme --json; echo "$output"; [ "$(yq -p=json -r '.status' <<< "$output")" = "$1" ]; }
  tenant acme 1
  shown pending
  "$CTM" apply acme -y
  shown ok
  echo "# more" >> "$ANFS_CTM_TENANTS_DIR/lab/acme/lab.yml"
  shown changed
  yq -i '.number = 300' "$ANFS_CTM_TENANTS_DIR/lab/acme/tenant.yml"
  shown invalid
}

@test "two tenants: nothing of one's numbers is the other's" {
  tenant acme 1; tenant beta 2
  "$CTM" apply acme -y; "$CTM" apply beta -y
  [ "$(pve '.vms | keys | join(" ")')" = "1041 4300101 4300201" ]
  [ "$(pve '.vnets | keys | join(" ")')" = "t430011 t430021" ]
  [ "$(pve '[.vnets[].subnets.s.cidr] | join(" ")')" = "10.43.1.0/24 10.43.2.0/24" ]
  [ "$(pve '.vms["4300201"].config.ipconfig0')" = "gw=x,ip=10.43.2.11/24" ]
  run "$CTM" test acme; [ "$status" -eq 0 ]
  run "$CTM" test beta; [ "$status" -eq 0 ]
}

@test "instances: one keeps its number; a new one does not take one being removed" {
  tenant acme 1 '{a: {image: debian-13, cores: 1, memory: 256M, disk: 5G}, b: {image: debian-13, cores: 1, memory: 256M, disk: 5G}}'
  "$CTM" apply acme -y
  tenant acme 1 '{aa: {image: debian-13, cores: 1, memory: 256M, disk: 5G}, b: {image: debian-13, cores: 1, memory: 256M, disk: 5G}}'
  run "$CTM" list
  [[ "$output" == *changed* ]]
  run "$CTM" apply acme -y
  [ "$status" -eq 0 ]
  [[ "$output" == *"instance a "*remove*"its disk goes with it"* ]]
  [ "$(pve '.vms["4300102"].config.name')" = b.acme ]
  [ "$(pve '.vms["4300103"].config.name')" = aa.acme ]
  [ "$(pve '.vms["4300101"]')" = null ]
}

@test "taken: a pool, a VNI or a VM ID that is there and not ctm's is refused before the apply" {
  tenant acme 1
  pve_set '.pools["ctm/acme"] = ""'
  run "$CTM" apply acme -y
  [ "$status" -eq 1 ]
  [[ "$output" == *"pool ctm/acme: in Proxmox already"* ]]
  pve_set 'del(.pools["ctm/acme"]) | .vnets.other = {"def": {"vnet": "other", "zone": "tenants", "tag": 430011}, "subnets": {}}'
  run "$CTM" apply acme -y
  [[ "$output" == *"network other: in Proxmox already (VNI 430011)"* ]]
  pve_set 'del(.vnets.other) | .vms["4300101"] = .vms["1041"]'
  run "$CTM" apply acme -y
  [ "$status" -eq 1 ]
  [[ "$output" == *"VM ID 4300101 is another guest's already"* ]]
  run ! grep -q ' apply ' "$FAKE_TOFU_LOG"
}

@test "own: another tenant's VM, network or pool in the plan is refused by name, nothing applied" {
  tenant acme 1; tenant beta 2
  "$CTM" apply acme -y; "$CTM" apply beta -y
  local A="$STATE/sites/lab/lab/acme/terraform.tfstate" B="$STATE/sites/lab/lab/beta/terraform.tfstate" n c
  cp "$A" "$T/a"; cp "$FAKE_PVE_STATE" "$T/was"; : > "$FAKE_TOFU_LOG"
  # one of beta's things in acme's state: the plan would remove it
  for n in "vm/web1 VM 4300201" "vnet network t430021" "pool pool ctm/beta" "subnet subnet 10.43.2.0/24"; do
    K="${n%% *}" B="$B" yq -p=json -o=json '.[strenv(K) + "x"] = (load(strenv(B)) | .[strenv(K)])' "$T/a" > "$A"
    for c in "plan acme" "apply acme -y" "destroy acme"; do
      # shellcheck disable=SC2086
      if [[ $c == destroy* ]]; then typed acme $c; else run "$CTM" $c; fi
      echo "$c: $output"
      [ "$status" -eq 1 ]
      [[ "$output" == *"${n#* }: not lab/acme's"* ]]
      [[ "$output" == *"touches what is not the tenant's"* ]]
      cmp "$FAKE_PVE_STATE" "$T/was"
      [ ! -e "$STATE/sites/lab/lab/acme/tfplan" ]
    done
  done
  run ! grep -q ' apply ' "$FAKE_TOFU_LOG"
  # its own state again: as before
  cp "$T/a" "$A"
  run "$CTM" plan acme
  [ "$status" -eq 0 ]
  typed acme destroy acme
  [ "$status" -eq 0 ]
}

@test "own: a tenant given a new number may let go of what it had under the old one" {
  tenant acme 1
  "$CTM" apply acme -y
  tenant acme 3
  run "$CTM" plan acme
  echo "$output"
  [ "$status" -eq 0 ]
  # the old number another's in ctm's list: not its own any more
  echo "1 lab/beta" > "$STATE/numbers"
  run "$CTM" plan acme
  [ "$status" -eq 1 ]
  [[ "$output" == *"VM 4300101: not lab/acme's"* ]]
}

# own.py on a plan of one change. Usage: own <type> <before, JSON> <after, JSON>
own() {
  run python3 -IB "$PKG/home/.local/lib/anfs/tools/ctm/sh/own.py" acme 10.43.1.0/24 1 7 \
    <<< "{\"resource_changes\": [{\"type\": \"$1\", \"change\": {\"actions\": [\"update\"], \"before\": $2, \"after\": $3}}]}"
}

@test "own: what is made is of the number it has now, in its pool, on its network" {
  local vm=proxmox_virtual_environment_vm ok='"vm_id": 4300101, "pool_id": "ctm/acme", "network_device": [{"bridge": "t430011"}]'
  own $vm null "{$ok}"; [ "$status" -eq 0 ]
  own $vm null "{${ok/4300101/4300701}}"; [ "$status" -eq 1 ]     # had, not has
  own $vm "{${ok/4300101/4300701}}" null; [ "$status" -eq 0 ]
  local id
  for id in 1041 4300100 4301001 14300101 4400101 null; do
    own $vm "{${ok/4300101/$id}}" null; echo "$id: $output"; [ "$status" -eq 1 ]
  done
  own $vm null "{${ok/ctm\/acme/ctm/acme2}}"; [ "$status" -eq 1 ]
  own $vm null "{${ok/t430011/vmbr0}}"; [ "$status" -eq 1 ]
  [[ "$output" == *"a network card is on vmbr0"* ]]
  own $vm null '{"vm_id": 4300101}'; [ "$status" -eq 1 ]
  own $vm '{"vm_id": 4300101, "pool_id": null, "network_device": [{"bridge": "vmbr0"}]}' "{$ok}"; [ "$status" -eq 0 ]
  own proxmox_sdn_vnet null '{"id": "t430011", "tag": 430021}'; [ "$status" -eq 1 ]
  [[ "$output" == *"VNI 430021"* ]]
  own proxmox_sdn_subnet null '{"vnet": "t430011", "cidr": "10.43.2.0/24"}'; [ "$status" -eq 1 ]
  own proxmox_virtual_environment_user null '{}'; [ "$status" -eq 1 ]
}

@test "test: a guest made by hand, one stopped, one on another network fail it, by name" {
  tenant acme 1
  "$CTM" apply acme -y
  pve_set '.vms["555"] = {"node": "pve1", "pool": "ctm/acme", "status": "running", "disk": 50, "config": {"name": "byhand", "cores": 4, "memory": 512}}'
  run "$CTM" test acme
  [ "$status" -eq 1 ]
  [[ "$output" == *"qemu 555"*failed*"byhand: in the pool, not in the tenant's files"* ]]
  [[ "$output" == *"quota cores"*failed*"5 of 2"* ]]
  pve_set 'del(.vms["555"]) | .vms["4300101"].status = "stopped" | .vms["4300101"].config.net0 = "virtio=x,bridge=vmbr0"'
  run "$CTM" test acme
  [ "$status" -eq 1 ]
  [[ "$output" == *"stopped, not running; network vmbr0, not t430011"* ]]
}

@test "secret: masked in a failing provider's words, in no argument, file or log" {
  tenant acme 1
  FAKE_TOFU_FAIL=plan run "$CTM" -v plan acme
  [ "$status" -eq 1 ]
  [[ "$output" == *"<PROXMOX_VE_API_TOKEN>"* ]]
  no_secret
  FAKE_TOFU_FAIL=apply run "$CTM" -d apply acme -y
  [ "$status" -eq 1 ]
  # the provider's words are in the row and in the last line, and the token is not
  [[ "$output" == *"failed"*"stopped part way: 500 for token <PROXMOX_VE_API_TOKEN>"*"; what it made is in ctm's state"* ]]
  [[ "${lines[-1]}" == "ctm: lab/acme at lab stopped part way: 500 for token <PROXMOX_VE_API_TOKEN>"* ]]
  no_secret
  run "$CTM" list
  [[ "$output" == *failed* ]]
  run "$CTM" apply acme -y
  [ "$status" -eq 0 ]
  no_secret
  grep -q 'token: yes' "$FAKE_TOFU_LOG"
}

@test "private: the state, its directory and the plan's are the operator's alone" {
  tenant acme 1
  "$CTM" apply acme -y
  [ "$(stat -c %a "$STATE/sites/lab/lab/acme/terraform.tfstate")" = 600 ]
  [ "$(stat -c %a "$STATE/sites/lab/lab/acme")" = 700 ]
  [ -z "$(find "$STATE" "$XDG_CACHE_HOME/anfs" -perm /077 ! -type l | head)" ]
}

# --- removal ---

@test "destroy: its name typed, all of it gone, the other tenant as it was, its number kept" {
  tenant acme 1; tenant beta 2
  "$CTM" apply acme -y; "$CTM" apply beta -y
  run "$CTM" destroy acme -y </dev/null
  [ "$status" -eq 77 ]
  [ "$(pve '.vms["4300101"].pool')" = ctm/acme ]
  typed beta destroy acme
  [[ "$output" == *"not confirmed: nothing done"* ]]
  [ "$(pve '.vms["4300101"].pool')" = ctm/acme ]
  run "$CTM" destroy acme -n
  [ "$status" -eq 0 ]
  [[ "$output" == *"router's leg {name: acme"* && "$output" == *"instance web1"*remove* ]]
  [ "$(pve '.vms["4300101"].pool')" = ctm/acme ]
  typed acme destroy acme
  [ "$status" -eq 0 ]
  [[ "$output" == *"nothing of it left in Proxmox"* ]]
  [ "$(pve '.vms | keys | join(" ")')" = "1041 4300201" ]
  [ "$(pve '.vnets | keys | join(" ")')" = t430021 ]
  [ "$(pve '.pools | keys | join(" ")')" = "ctm ctm/beta" ]
  [ ! -e "$STATE/sites/lab/lab/acme" ]
  grep -qx '1 lab/acme' "$STATE/numbers"
  run "$CTM" list
  [[ "${lines[0]}" == lab/acme$'\t'pending* ]]
}

@test "destroy: with its files gone and the site offering less; what ctm did not make stops it" {
  tenant acme 1
  "$CTM" apply acme -y
  rm -r "$ANFS_CTM_TENANTS_DIR/lab/acme"
  run "$CTM" list
  [[ "$output" == lab/acme$'\t'"no files"$'\t'1$'\t'lab ]]
  offer '.images.ok = false'
  pve_set '.vms["555"] = {"node": "pve1", "pool": "ctm/acme", "status": "running", "disk": 5, "config": {"name": "byhand"}}'
  typed acme destroy acme
  [ "$status" -eq 1 ]
  [[ "$output" == *"qemu 555: byhand: in the pool, not made by ctm"* ]]
  [ "$(pve '.vms["4300101"].pool')" = ctm/acme ]
  pve_set 'del(.vms["555"])'
  typed acme destroy acme
  [ "$status" -eq 0 ]
  [ "$(pve '.pools | keys | join(" ")')" = ctm ]
}

# --- what ctm shares with cim ---

@test "pins: OpenTofu and the provider are cim's" {
  local cim="$PKG/../cloud-infrastructure-manager/home/.local/lib/anfs/tools/cim/sh/tofu.sh"
  [[ -f "$cim" ]] || skip "cim is not beside ctm"
  for p in TOFU PROXMOX; do
    [ "$(sed -n "s/^CIM_PIN_$p=//p" "$cim")" = "$(sed -n "s/^CTM_PIN_$p=//p" "$PKG/home/.local/lib/anfs/tools/ctm/sh/tofu.sh")" ]
  done
}

@test "leg: it is what cim's router kind takes" {
  local kind="$PKG/../cloud-infrastructure-manager/home/.local/lib/anfs/tools/cim/kinds/router/variables.tf" k
  [[ -f "$kind" ]] || skip "cim is not beside ctm"
  for k in name bridge cidr vip first; do
    sed -n '/legs = optional/,/})), \[\])/p' "$kind" | grep -qE "^ +$k +="
  done
}

@test "show: a tenant that was applied with no instance shows none" {
  tenant acme 1 '{}'
  "$CTM" -q apply acme -y
  run "$CTM" show acme --json
  [ "$status" -eq 0 ]
  [ "$(yq -p=json -oy '.instances // [] | length' <<< "$output")" = 0 ] || { echo "$output"; false; }
}
