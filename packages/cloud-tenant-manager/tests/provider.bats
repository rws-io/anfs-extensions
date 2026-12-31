#!/usr/bin/env bats
# The real OpenTofu and the real pinned provider, through ctm, against the stand-in API: what the
# provider asks of Proxmox, and that none of it is what ctm's token is refused by the rights as
# documented. It downloads the provider: skipped without the network. A cluster is still the proof.

bats_require_minimum_version 1.5.0
load helper
setup() {
  ctm_setup
  command -v tofu >/dev/null || skip "no OpenTofu here"
  curl -fsm 10 -o /dev/null https://registry.opentofu.org/.well-known/terraform.json || skip "no way to the provider's registry"
  printf '#!/usr/bin/env bash\nshift 4\nexec tofu "$@"\n' > "$T/bin/mise"
}
teardown() { ctm_teardown; }

@test "provider: made, unchanged on a second plan, grown, removed; no call refused; no secret kept" {
  tenant acme 1
  # the real plan's id is the same each time, and is what apply takes
  run "$CTM" plan acme --json
  echo "$output"
  id="$(jl .result.plan)"
  run "$CTM" plan acme --json; [ "$(jl .result.plan)" = "$id" ]
  run "$CTM" apply acme --plan "$id" -y
  echo "$output"
  [ "$status" -eq 0 ]
  sort "$T/calls" | uniq -c
  run ! grep ' 40[13]$' "$T/calls"
  no_secret
  run "$CTM" test acme
  echo "$output"
  [ "$status" -eq 0 ]
  run "$CTM" plan acme
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$output" == *"no change"* ]]
  # a newer image rebuilds nothing; HA having moved it moves nothing back
  offer '.images.images += [{"name": "debian-13-20270101", "volid": "nas-images:import/debian-13-20270101.qcow2"}]'
  pve_set '.vms["4300101"].node = "pve1"'
  run "$CTM" plan acme
  echo "$output"
  [[ "$output" == *"no change"* ]]
  # more memory is an update in place
  tenant acme 1 '{web1: {image: debian-13, cores: 1, memory: 1G, disk: 10G}}'
  run "$CTM" plan acme --json; id="$(jl .result.plan)"
  # changed there by hand since: another plan
  pve_set '.vms["4300101"].config.cores = 2'
  run "$CTM" apply acme --plan "$id" -y
  echo "$output"
  [ "$status" -eq 75 ]
  [ "$(pve '.vms["4300101"].config.memory')" = 512 ]
  pve_set '.vms["4300101"].config.cores = 1'
  run "$CTM" apply acme --plan "$id" -y
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$output" == *"instance web1"*update*"memory.dedicated: it restarts"* ]]
  [ "$(pve '.vms["4300101"].config.memory')" = 1024 ]
  # another image name is another instance, and says so
  tenant acme 1 '{web1: {image: debian-13-20261101, cores: 1, memory: 1G, disk: 10G}}'
  run "$CTM" plan acme
  echo "$output"
  [[ "$output" == *"instance web1"*remove*"rebuilt, what is on its disk is lost"* ]]
  typed acme destroy acme
  echo "$output"
  [ "$status" -eq 0 ]
  [ "$(pve '.vms | keys | join(" ")')" = 1041 ]
  [ "$(pve '.vnets | keys | length')" = 0 ]
  [ "$(pve '.running | keys | length')" = 0 ]
  [ "$(pve '.pools | keys | join(" ")')" = ctm ]
  sort "$T/calls" | uniq -c
  # the one refusal: after its own DELETE the provider asks for the VM until it is gone, and a VM in
  # no pool of ctm's is a 403 to ctm, which the provider takes as gone
  [ "$(grep -E ' 40[13]$' "$T/calls")" = "GET /nodes/pve1/qemu/4300101/status/current 403" ]
  no_secret
}

@test "provider: a plan made on another tenant's state is refused, and the other's things stay" {
  tenant acme 1; tenant beta 2
  "$CTM" apply acme -y
  "$CTM" apply beta -y
  cp "$FAKE_PVE_STATE" "$T/was"
  cp "$STATE/sites/lab/lab/beta/terraform.tfstate" "$STATE/sites/lab/lab/acme/terraform.tfstate"
  run "$CTM" apply acme -y
  echo "$output"
  [ "$status" -eq 1 ]
  [[ "$output" == *"pool ctm/beta: not lab/acme's"* && "$output" == *"network t430021: not lab/acme's"* && "$output" == *"VM 4300201: not lab/acme's"* ]]
  typed acme destroy acme
  echo "$output"
  [ "$status" -eq 1 ]
  [[ "$output" == *"VM 4300201: not lab/acme's"* ]]
  [ "$(pve '.vms | keys | join(" ")')" = "$(yq -p=json -oy -r '.vms | keys | join(" ")' "$T/was")" ]
  [ "$(pve '.vnets | keys | join(" ")')" = "t430011 t430021" ]
}

@test "provider: one shut down stays so through an apply; a new key touches none there is" {
  tenant acme 1 '{web1: {image: debian-13, cores: 1, memory: 512M, disk: 5G}, web2: {image: debian-13, cores: 1, memory: 256M, disk: 5G, state: stopped}}'
  "$CTM" -q apply acme -y
  # made and not started, nor with its node
  [ "$(pve '.vms["4300102"] | .status + " " + (.config.onboot | tostring)')" = "stopped 0" ]
  "$CTM" -q instance down acme web1
  run "$CTM" plan acme
  echo "$output"
  [[ "$output" == *"no change"* ]]
  "$CTM" -q instance up acme web1
  run "$CTM" plan acme
  [[ "$output" == *"no change"* ]]
  # by the file alone: the apply's, by the power
  pve_set 'del(.vms[].did)'
  yq -i '.instances.web1.state = "stopped"' "$ANFS_CTM_TENANTS_DIR/lab/acme/lab.yml"
  run "$CTM" apply acme -y
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$output" == *"instance web1"*update*"on_boot, started: its power is cut"* ]]
  [ "$(pve '.vms["4300101"] | .status + " " + (.did | join(" "))')" = "stopped stop" ]
  "$CTM" -q instance up acme web1
  pve_set 'del(.vms[].did)'
  # the keys: for those made from now on
  yq -i '.ssh_keys = ["ssh-ed25519 AAAANEW op"]' "$ANFS_CTM_TENANTS_DIR/lab/acme/tenant.yml"
  run "$CTM" plan acme
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$output" == *"no change"* ]]
  "$CTM" -q update acme --instances 4 --cores 8
  "$CTM" -q instance create acme web3 --image debian-13 --cores 1 --memory 256M --disk 5G --tenant-keys
  run "$CTM" apply acme -y
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$output" != *"instance web1"* && "$output" != *"instance web2"* ]]
  [ "$(pve '[.vms["4300101"], .vms["4300102"]] | map(has("did")) | join(" ")')" = "false false" ]
  [[ "$(pve '.vms["4300101"].config.sshkeys')" != *AAAANEW* && "$(pve '.vms["4300103"].config.sshkeys')" == *AAAANEW* ]]
  run ! grep ' 40[13]$' "$T/calls"
  # made again from another image, it is a new one: today's keys
  sed -i 's/web1: {image: debian-13,/web1: {image: debian-13-20261101,/' "$ANFS_CTM_TENANTS_DIR/lab/acme/lab.yml"
  "$CTM" -q apply acme -y
  [[ "$(pve '.vms["4300101"].config.sshkeys')" == *AAAANEW* ]]
  # the provider's own look for the one it removed, as in a destroy (above)
  [ "$(grep ' 40[13]$' "$T/calls")" = "GET /nodes/pve3/qemu/4300101/status/current 403" ]
  no_secret
}

@test "provider: a login at the console: its hash sent as it is, masked, and no change after; the others' plan stays empty" {
  local h='$6$abcdefgh$'"$(printf 'Ab./%.0s' {1..21})zz"
  tenant acme 1 '{web1: {image: debian-13, cores: 1, memory: 256M, disk: 5G}}'
  "$CTM" -q apply acme -y
  run "$CTM" plan acme; [[ "$output" == *"no change"* ]]
  "$CTM" instance create acme web2 --image debian-13 --cores 1 --memory 256M --disk 5G --tenant-keys --console-user rob --console-password-hash "$h"
  run "$CTM" plan acme
  echo "$output"
  [[ "$output" == *"1 to change"* && "$output" != *"instance web1"* && "$output" != *"$h"* ]]
  pve_set 'del(.vms[].did)'
  run "$CTM" -v apply acme -y
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$output" != *"$h"* ]]
  [ "$(H="$h" pve '.vms["4300102"].config | .ciuser + " " + (.cipassword == strenv(H) | tostring)')" = "rob true" ]
  [[ "$(pve '.vms["4300102"].config.sshkeys')" == *AAAAC3* ]]
  [ "$(pve '.vms["4300101"] | [has("did"), (.config | has("ciuser")), (.config | has("cipassword"))] | join(" ")')" = "false false false" ]
  # Proxmox reads it back as stars
  run "$CTM" plan acme
  echo "$output"
  [[ "$output" == *"no change"* ]]
  run "$CTM" test acme; [ "$status" -eq 0 ]
  # a new key changes nothing of it, its login neither
  yq -i '.ssh_keys = ["ssh-ed25519 AAAANEW op"]' "$ANFS_CTM_TENANTS_DIR/lab/acme/tenant.yml"
  "$CTM" -q apply acme -y
  [ "$(H="$h" pve '.vms["4300102"].config | .ciuser + " " + (.cipassword == strenv(H) | tostring)')" = "rob true" ]
  run "$CTM" plan acme; [[ "$output" == *"no change"* ]]
  # its console alone, no key at all
  "$CTM" -q update acme --instances 3 --cores 3
  "$CTM" -q instance create acme web3 --image debian-13 --cores 1 --memory 256M --disk 5G --console-user rob --console-password-hash "$h"
  "$CTM" -q apply acme -y
  [ "$(pve '.vms["4300103"].config | .ciuser + " " + (.sshkeys // "none")')" = "rob none" ]
  run "$CTM" plan acme; [[ "$output" == *"no change"* ]]
  # in nothing others read, and in no log
  [ -z "$(find "$HOME" -type f -perm /077 -exec grep -lF -- "$h" {} +)" ]
  run ! grep -rlF -- "$h" "$XDG_STATE_HOME/anfs/anfs.log" "$XDG_STATE_HOME/anfs/tools/ctm/logs" "$XDG_STATE_HOME/anfs/runs"
  typed acme destroy acme
  [ "$status" -eq 0 ]
  [[ "$output" != *"$h"* ]]
  run ! grep ' 401$' "$T/calls"
  no_secret
}

# What ctm 0.4.0 left on a site (tests/made-by-0.4.0, its own files, state and VMs, made with it):
# web1 runs, web2 is shut down, db1 has a login at its console
made_by_0_4_0() {
  local d="$BATS_TEST_DIRNAME/made-by-0.4.0"
  cp -R "$d/tenants/." "$ANFS_CTM_TENANTS_DIR/"
  # its directory as an apply leaves it: a tofu init beside a state it does not know empties it
  local s="$STATE/sites/lab/lab/acme"
  mkdir -p "$s"
  printf 'terraform {\n  backend "local" {}\n}\n' > "$s/main.tf"
  tofu -chdir="$s" init -input=false -backend-config="path=$s/terraform.tfstate" > /dev/null
  cp -R "$d/state/." "$STATE/"
  cp "$d/pve.json" "$FAKE_PVE_STATE"
  pve_set 'del(.vms[].did)'
}
did() { pve ".vms[\"430010$1\"] | .status + \" \" + ((.did // []) | join(\" \"))"; }

@test "provider: what 0.4.0 made is as it was: no change; a key of a new one's own touches no other" {
  made_by_0_4_0
  cp "$FAKE_PVE_STATE" "$T/was"
  run "$CTM" list; [[ "$output" == *$'\t'ok$'\t'* ]]
  run "$CTM" plan acme
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$output" == *"no change"* ]]
  run "$CTM" test acme; echo "$output"; [ "$status" -eq 0 ]
  # its sizes said again as they are
  "$CTM" -q instance update acme web1 --cores 1 --memory 512M --disk 10G
  run "$CTM" apply acme -y
  [[ "$output" == *"no change"* ]]
  cmp "$FAKE_PVE_STATE" "$T/was"
  "$CTM" -q update acme --cores 8
  "$CTM" -q instance create acme app1 --image debian-13 --cores 1 --memory 256M --disk 5G --tenant-keys --ssh-public-key "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIG93bm93bm93bm93bm93bm93bm93bm93bm93bm93bm93 app"
  run "$CTM" apply acme -y
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$output" == *"instance app1"*create* && "$output" != *"instance web"* && "$output" != *"instance db1"* ]]
  [ "$(pve '.vms["4300104"].config.sshkeys')" = "$(pve '.vms["4300101"].config.sshkeys')%0Assh-ed25519%20AAAAC3NzaC1lZDI1NTE5AAAAIG93bm93bm93bm93bm93bm93bm93bm93bm93bm93bm93%20app" ]
  run "$CTM" plan acme; [[ "$output" == *"no change"* ]]
  [ "$(did 1); $(did 2); $(did 3)" = "running ; stopped ; running " ]
  # its own alone
  "$CTM" -q update acme --instances 5
  "$CTM" -q instance create acme app2 --image debian-13 --cores 1 --memory 256M --disk 5G --ssh-public-key "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIG93bm93bm93bm93bm93bm93bm93bm93bm93bm93bm93 app"
  "$CTM" -q apply acme -y
  [ "$(pve '.vms["4300105"].config.sshkeys')" = "ssh-ed25519%20AAAAC3NzaC1lZDI1NTE5AAAAIG93bm93bm93bm93bm93bm93bm93bm93bm93bm93bm93%20app" ]
  # by hand, later: nothing is done to it
  yq -i 'del(.instances.app1.ssh_public_key)' "$ANFS_CTM_TENANTS_DIR/lab/acme/lab.yml"
  run "$CTM" plan acme
  echo "$output"
  [[ "$output" == *"no change"* ]]
}

@test "provider: a new instance upgrades nothing at its first boot; one of before is left as it is, until it is made again" {
  made_by_0_4_0
  upgrades() { pve ".vms[\"430010$1\"].config.ciupgrade // \"not said\""; }
  # by the state they were made with it on: no plan has it
  [ "$(yq -p=json -oy '[.resources[] | select(.type == "proxmox_virtual_environment_vm") | .instances[].attributes.initialization[0].upgrade] | unique | join(" ")' "$STATE/sites/lab/lab/acme/terraform.tfstate")" = true ]
  cp "$FAKE_PVE_STATE" "$T/was"
  run "$CTM" plan acme; echo "$output"
  [[ "$output" == *"no change"* ]]
  "$CTM" -q update acme --cores 8
  "$CTM" -q instance create acme app1 --image debian-13 --cores 1 --memory 256M --disk 5G --tenant-keys
  run "$CTM" apply acme -y; echo "$output"
  [ "$status" -eq 0 ]
  [[ "$output" == *"instance app1"*create* && "$output" != *"instance web"* && "$output" != *"instance db1"* ]]
  [ "$(upgrades 4)" = 0 ]
  cmp <(pve '.vms | pick(["4300101", "4300102", "4300103"])') <(yq -p=json -oy '.vms | pick(["4300101", "4300102", "4300103"])' "$T/was")
  run "$CTM" plan acme; [[ "$output" == *"no change"* ]]
  # changed for something else: it is not sent along
  "$CTM" -q instance update acme web1 --cores 2
  "$CTM" -q apply acme -y
  [ "$(upgrades 1)" = "not said" ]
  # from another image it is a new one
  sed -i '/web1/s/debian-13/debian-13-20261101/' "$ANFS_CTM_TENANTS_DIR/lab/acme/lab.yml"
  run "$CTM" apply acme -y; echo "$output"
  [ "$status" -eq 0 ]
  [ "$(upgrades 1)" = 0 ]
  [ "$(upgrades 2) $(upgrades 3)" = "not said not said" ]
  run ! grep ' 40[13]$' <(grep -v 'status/current 403' "$T/calls")
}

@test "provider: cores, memory, a larger disk change in place: the power cut for the first two alone, deaf or not; the others left alone" {
  made_by_0_4_0
  "$CTM" -q update acme --cores 8
  local disk; disk="$(pve '.vms["4300101"].config.virtio0 | sub(",.*", "")')"
  # Usage: sized <row> <did> <update args...>
  sized() {
    local row="$1" want="$2"; shift 2
    pve_set 'del(.vms[].did)'
    "$CTM" -q instance update acme web1 "$@"
    run "$CTM" apply acme -y
    echo "$output"
    [ "$status" -eq 0 ]
    grep -qE "instance web1 .*update .*$row\$" <<< "$output"
    [[ "$output" != *"instance web2"* && "$output" != *"instance db1"* && "$output" != *remove* ]]
    did 1
    [ "$(did 1)" = "running $want" ]
    [ "$(did 2); $(did 3)" = "stopped ; running " ]
    [ "$(pve '.vms["4300101"].config.virtio0 | sub(",.*", "")')" = "$disk" ]
    run "$CTM" plan acme; echo "$output"; [[ "$output" == *"no change"* ]]
    run "$CTM" test acme; echo "$output"; [ "$status" -eq 0 ]
  }
  sized "cpu.cores: it restarts" "stop start" --cores 2
  pve_set '.vms["4300101"].deaf = true'
  sized "memory.dedicated: it restarts" "stop start" --memory 1G
  sized "memory.dedicated: it restarts" "stop start" --memory 512M
  sized "disk.size" "resize" --disk 12G
  sized "cpu.cores, disk.size, memory.dedicated: it restarts" "stop resize start" --cores 1 --memory 768M --disk 20G
  [ "$(pve '.vms["4300101"] | [.config.cores, .config.memory, .disk] | join(" ")')" = "1 768 20" ]
  run ! grep ' 40[13]$' "$T/calls"
  run ! grep '^DELETE' "$T/calls"
}

@test "provider: one that is shut down changes and stays so; shut down first, no power is cut" {
  made_by_0_4_0
  "$CTM" -q instance update acme web2 --cores 1 --memory 512M --disk 8G
  run "$CTM" apply acme -y
  echo "$output"
  [ "$status" -eq 0 ]
  grep -qE "instance web2 .*update .*cpu.cores, disk.size, memory.dedicated\$" <<< "$output"
  [ "$(did 2)" = "stopped resize" ]
  [ "$(pve '.vms["4300102"] | [.config.cores, .config.memory, .disk, .config.onboot] | join(" ")')" = "1 512 8 0" ]
  run "$CTM" plan acme; [[ "$output" == *"no change"* ]]
  "$CTM" -q instance down acme web1
  "$CTM" -q instance update acme web1 --cores 2 --disk 11G
  "$CTM" -q apply acme -y
  "$CTM" -q instance up acme web1
  [ "$(did 1)" = "running shutdown resize start" ]
  run "$CTM" plan acme; [[ "$output" == *"no change"* ]]
}

@test "provider: a disk that would shrink stops the plan; one whose making failed is made again" {
  made_by_0_4_0
  cp "$FAKE_PVE_STATE" "$T/was"
  sed -i 's/disk: 10G}/disk: 9G}/' "$ANFS_CTM_TENANTS_DIR/lab/acme/lab.yml"
  run "$CTM" apply acme -y
  echo "$output"
  [ "$status" -eq 1 ]
  [[ "$output" == *"instance web1: its disk has 10G and its file says 9G"* ]]
  cmp "$FAKE_PVE_STATE" "$T/was"
  # grown there by hand: the file is behind
  sed -i 's/disk: 9G}/disk: 10G}/' "$ANFS_CTM_TENANTS_DIR/lab/acme/lab.yml"
  pve_set '.vms["4300101"].disk = 15 | .vms["4300101"].config.virtio0 |= sub("size=10G", "size=15G")'
  run "$CTM" plan acme
  [ "$status" -eq 1 ]
  [[ "$output" == *"its disk has 15G and its file says 10G"* ]]
  "$CTM" -q instance update acme web1 --disk 15G
  run "$CTM" plan acme; [[ "$output" == *"no change"* ]]
  yq -i -p=json -o=json '(.resources[] | select(.type == "proxmox_virtual_environment_vm") | .instances[] | select(.index_key == "web1")).status = "tainted"' \
    "$STATE/sites/lab/lab/acme/terraform.tfstate"
  run "$CTM" plan acme
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$output" == *"instance web1"*remove*rebuilt* ]]
}
