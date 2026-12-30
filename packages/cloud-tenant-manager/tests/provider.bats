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

@test "provider: one shut down stays so through an apply; a new key cuts a running one's power, no disk lost" {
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
  # the keys
  yq -i '.ssh_keys = ["ssh-ed25519 AAAANEW op"]' "$ANFS_CTM_TENANTS_DIR/lab/acme/tenant.yml"
  run "$CTM" apply acme -y
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$output" == *"instance web1"*update*"keys: it restarts"* ]]
  [[ "$output" == *"instance web2"*update*"keys"* && "$output" != *remove* ]]
  pve '.vms'
  [ "$(pve '.vms["4300101"].did | join(" ")')" = "cloudinit stop start" ]
  [ "$(pve '.vms["4300102"] | .status + " " + (.did | join(" "))')" = "stopped cloudinit" ]
  [[ "$(pve '.vms["4300101"].config.sshkeys')" == *AAAANEW* ]]
  run ! grep ' 40[13]$' "$T/calls"
  no_secret
}

@test "provider: a login at the console: its hash sent as it is, masked, and no change after; the others' plan stays empty" {
  local h='$6$abcdefgh$'"$(printf 'Ab./%.0s' {1..21})zz"
  tenant acme 1 '{web1: {image: debian-13, cores: 1, memory: 256M, disk: 5G}}'
  "$CTM" -q apply acme -y
  run "$CTM" plan acme; [[ "$output" == *"no change"* ]]
  "$CTM" instance create acme web2 --image debian-13 --cores 1 --memory 256M --disk 5G --console-user rob --console-password-hash "$h"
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
  # a new key makes the drive again, the login with it
  yq -i '.ssh_keys = ["ssh-ed25519 AAAANEW op"]' "$ANFS_CTM_TENANTS_DIR/lab/acme/tenant.yml"
  "$CTM" -q apply acme -y
  [ "$(H="$h" pve '.vms["4300102"].config | .ciuser + " " + (.cipassword == strenv(H) | tostring)')" = "rob true" ]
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
