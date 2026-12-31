#!/usr/bin/env bats
# An instance shut down, started, restarted and taken out: the guest, the file, and that the two
# do not silently disagree.

bats_require_minimum_version 1.5.0
load helper
setup() { ctm_setup; F="$ANFS_CTM_TENANTS_DIR/lab/acme/lab.yml"; }
teardown() { ctm_teardown; }

VM=4300101
go() { run --separate-stderr "$CTM" "$@"; echo "$*: $status: $output$stderr"; }
refused() { [ "$status" -eq 1 ]; [ "$(yq -p=json -oy '.field + " " + .code' <<< "${stderr_lines[-1]}")" = "$1" ]; }
# The result of an action, compact JSON; a path of it. Usage: res [<yq path>]
res() { grep '^{"result"' <<< "$output" | yq -p=json -o=json -I=0 ".result${1:-}"; }
guest() { pve ".vms[\"$VM\"] | $1"; }
# one row of instance list. Usage: listed <name> <status state>
listed() {
  "$CTM" instance list acme --json > "$T/list" 2> /dev/null
  [ "$(N="$1" yq -p=json -oy '.[] | select(.name == strenv(N)) | .status + " " + .state' "$T/list")" = "$2" ] || { cat "$T/list"; return 1; }
}
no_change() { go plan acme; [ "$status" -eq 0 ]; [[ "$output" == *"as its files say: no change"* ]]; }

@test "power: down is asked of the guest, written in the file, and an apply leaves it down" {
  tenant acme 1
  "$CTM" -q apply acme -y
  printf '# what runs\n%s\n# the end\n' "$(cat "$F")" > "$F"; "$CTM" -q apply acme -y
  listed web1 "running running"
  go instance down acme web1 -n
  [ "$status" -eq 0 ]; [[ "$output" == *plan* ]]; [ "$(guest .status)" = running ]
  go instance down acme web1 --json
  [ "$status" -eq 0 ]
  [ "$(res)" = '{"tenant":"lab/acme","site":"lab","name":"web1","status":"stopped","state":"stopped","acted":true,"answers":null}' ]
  [ "$(guest '.status + " " + (.did | join(" ")) + " " + (.config.onboot | tostring)')" = "stopped shutdown 0" ]
  [ "$(yq '.instances.web1.state' "$F")" = stopped ]
  grep -qx '# what runs' "$F"; grep -qx '# the end' "$F"
  listed web1 "stopped stopped"
  # what was ok is: nothing waits for an apply
  go list; [[ "$output" == *$'\tok\t'* ]]
  no_change
  "$CTM" -q apply acme -y
  [ "$(guest .status)" = stopped ]
  go test acme; [ "$status" -eq 0 ]
  # again: nothing is asked
  go instance down acme web1 --json
  [ "$status" -eq 0 ]; [ "$(res .acted)" = false ] ; [ "$(guest '.did | length')" = 1 ]
  # a VM whose file says stopped and that somebody started: the test says so, the apply stops it
  pve_set ".vms[\"$VM\"].status = \"running\""
  listed web1 "running stopped"
  go test acme; [ "$status" -eq 1 ]; [[ "$output" == *"running, not stopped"* ]]
  go plan acme; [[ "$output" == *"instance web1"*update*"started: its power is cut"* ]]
  pve_set ".vms[\"$VM\"].status = \"stopped\""
  # and up
  go instance up acme web1
  [ "$status" -eq 0 ]
  [ "$(guest '.status + " " + (.config.onboot | tostring)')" = "running 1" ]
  [ "$(yq '.instances.web1.state' "$F")" = running ]
  listed web1 "running running"
  no_change
  go instance up acme web1 --json
  [ "$(res .acted)" = false ]
  no_secret
}

@test "power: a guest that does not react is said to, and runs on; --force cuts its power" {
  tenant acme 1
  "$CTM" -q apply acme -y
  cp "$F" "$T/was"
  pve_set ".vms[\"$VM\"].deaf = true"
  go instance down acme web1 --json
  refused "name unresponsive"
  [[ "$stderr" == *"did not react to its power button in 90 seconds: it runs on, its file as it was"* ]]
  [ "$(guest .status)" = running ]; cmp "$F" "$T/was"
  go instance restart acme web1 --json
  refused "name unresponsive"
  cmp "$F" "$T/was"
  go instance down acme web1 --force
  [ "$status" -eq 0 ]
  [ "$(guest '.status + " " + (.did | join(" "))')" = "stopped stop" ]
  [ "$(yq '.instances.web1.state' "$F")" = stopped ]
}

@test "power: restart, and what cannot be" {
  tenant acme 1 '{web1: {image: debian-13, cores: 1, memory: 256M, disk: 5G}, web2: {image: debian-13, cores: 1, memory: 256M, disk: 5G, state: stopped}}'
  go instance down acme web1 --json; refused "name pending"
  go plan acme; [[ "$output" == *"instance web2"*"shut down"* ]]
  "$CTM" -q apply acme -y
  listed web1 "running running"; listed web2 "stopped stopped"
  cp "$F" "$T/was"
  go instance restart acme web1 --json
  [ "$status" -eq 0 ]
  [ "$(guest '.status + " " + (.did | join(" "))')" = "running reboot" ]
  cmp "$F" "$T/was"
  go instance restart acme web2 --json; refused "name stopped"
  go instance up acme nope --json; refused "name unknown"
  "$CTM" instance create acme web3 --image debian-13 --cores 1 --memory 256M --disk 5G --tenant-keys || true
  tenant acme 1 '{web1: {image: debian-13, cores: 1, memory: 256M, disk: 5G}, web2: {image: debian-13, cores: 1, memory: 256M, disk: 5G, state: off}}'
  go validate acme; [ "$status" -eq 1 ]; [[ "$output" == *'instances.web2.state: "off" is not running or stopped'* ]]
  tenant acme 1 '{web2: {image: debian-13, cores: 1, memory: 256M, disk: 5G, state: stopped}}'
  go instance down acme web1 --json; refused "name removed"
}

@test "power: Proxmox's failure is told as it is, and the file is as it was" {
  tenant acme 1
  "$CTM" -q apply acme -y
  cp "$F" "$T/was"
  # it did not do it
  pve_set ".vms[\"$VM\"].locked = true"
  go instance down acme web1 --force --json; refused "name refused"
  [[ "$stderr" == *"it is running: can't lock file"* ]]; cmp "$F" "$T/was"
  # a lock's timeout is not a guest that does not react
  go instance down acme web1 --json; refused "name refused"
  pve_set "del(.vms[\"$VM\"].locked)"
  # it is there, and in no pool of the tenant's
  pve_set ".vms[\"$VM\"].pool = \"ctm/beta\""
  go instance down acme web1 --json; refused "name pending"
  [ "$(guest .status)" = running ]
  pve_set ".vms[\"$VM\"].pool = \"ctm/acme\""
  # it went down for a restart, and did not come back
  pve_set ".vms[\"$VM\"].stays = true"
  go instance restart acme web1 --json; refused "name refused"
  [[ "$stderr" == *"it is stopped"* ]]; cmp "$F" "$T/was"
  "$CTM" -q instance up acme web1
  # the answer lost, the guest down: how it is now tells
  pve_set '.drop = "after"'
  go instance down acme web1 --json; [ "$status" -eq 0 ]
  [ "$(yq '.instances.web1.state' "$F")" = stopped ]
  "$CTM" instance up acme web1; cp "$F" "$T/was"
  # the answer lost and nothing after it: not known, and not written
  pve_set '.drop = "with"'
  go instance down acme web1 --json; refused "name unconfirmed"
  [[ "$stderr" == *"is not known; its file is as it was"* ]]; cmp "$F" "$T/was"
  [ "$(guest .status)" = stopped ]
  # nothing answers: nothing was asked
  go instance down acme web1 --json
  [ "$status" -eq 1 ]; [[ "$stderr" == *"the cluster could not be asked"* ]]; cmp "$F" "$T/was"
  # back: the two are shown side by side, and an apply does what the file says
  pve_set 'del(.dropped)'
  listed web1 "stopped running"
  go plan acme; [[ "$output" == *"instance web1"*update*"it is started"* ]]
  "$CTM" -q apply acme -y
  listed web1 "running running"
  no_secret
}

@test "power: another tenant's VM ID in ctm's record is refused, and nothing is asked of Proxmox" {
  tenant acme 1; tenant beta 2
  "$CTM" apply acme -y; "$CTM" -q apply beta -y
  yq -i -p=json -o=json '.instances.web1.vm_id = 4300201' "$STATE/sites/lab/lab/acme/model.json"
  : > "$T/calls"
  go instance down acme web1 --force
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"VM 4300201: not lab/acme's"* ]]
  [ ! -s "$T/calls" ]
  [ "$(pve '.vms["4300201"].status')" = running ]
}

@test "power: under the tenant's lock, and to its end when its caller has gone" {
  tenant acme 1
  "$CTM" -q apply acme -y
  # one more to make, so that the apply waits in the middle
  "$CTM" instance create acme web2 --image debian-13 --cores 1 --memory 256M --disk 5G --tenant-keys
  FAKE_TOFU_WAIT="$T/go" "$CTM" apply acme -y > /dev/null 2>&1 3>&- &
  local pid=$!
  until_ok test -e "$T/go.on"
  go instance down acme web1 --json; [ "$status" -eq 75 ]
  [ "$(yq -p=json .code <<< "${stderr_lines[-1]}")" = locked ]
  go instance remove acme web1 --json; [ "$status" -eq 75 ]
  touch "$T/go"; wait "$pid"
  ( set +e; "$CTM" instance down acme web1 --json; echo $? > "$T/rc" ) 2> /dev/null | true
  until_ok test -s "$T/rc"
  [ "$(cat "$T/rc")" = 0 ]
  [ "$(yq '.instances.web1.state' "$F") $(guest .status)" = "stopped stopped" ]
}

@test "instance remove: its lines alone; it is there until the apply destroys it" {
  tenant acme 1 '{}' '{instances: 4, cores: 4, memory: 4G, disk: 40G}'
  cat > "$F" <<'Y'
# acme's, at the lab
networks: {default: {}} # one

# what runs
instances:
  # the first
  web1: {image: debian-13, cores: 1, memory: 512M, disk: 10G} # keep
  # the second
  db1:
    image: debian-13-20261101
    cores: 1 # one
    # more is asked
    memory: 1G # more
    disk: 5G
  # after the second
# the end
Y
  "$CTM" -q apply acme -y
  cp "$F" "$T/was"; cp "$FAKE_PVE_STATE" "$T/cluster"
  go instance remove acme db1 -n; [ "$status" -eq 0 ]; [[ "$output" == *plan* ]]; cmp "$F" "$T/was"
  go instance remove acme db1 --json
  [ "$status" -eq 0 ]
  [ "$(res)" = '{"tenant":"lab/acme","site":"lab","name":"db1","state":"removed","made":true}' ]
  sed '9,14d' "$T/was" | cmp - "$F"
  cmp "$FAKE_PVE_STATE" "$T/cluster"
  # it runs still
  listed db1 "running removed"; listed web1 "running running"
  go instance show acme db1 --json
  [ "$(yq -p=json -oy '.state + " " + .address + " " + .memory + " " + (.vmid | tostring)' <<< "$output")" = "removed 10.43.1.12 1024M 4300102" ]
  go show acme --json
  [ "$(yq -p=json -oy '.instances[] | select(.name == "db1") | .state' <<< "$output")" = removed ]
  go instance remove acme db1 --json; refused "name removed"
  go instance create acme db1 --image debian-13 --cores 1 --memory 512M --disk 5G --tenant-keys --json
  [ "$status" -eq 73 ]; [[ "$stderr" == *"still there: ctm apply destroys it first"* ]]
  go plan acme
  [[ "$output" == *"instance db1"*remove*"its disk goes with it"* ]]
  go show acme --json
  [ "$(yq -p=json -oy '[.instances[] | .name + " " + .state] | join(",")' <<< "$output")" = "web1 running,db1 removed" ]
  "$CTM" -q apply acme -y
  [ "$(pve '.vms | keys | join(" ")')" = "1041 $VM" ]
  go instance list acme --json; [ "$(yq -p=json -oy 'length' <<< "$output")" = 1 ]
  go instance show acme db1 --json; refused "name unknown"
  # the last of them, then a new one in what is left
  go instance remove acme web1; [ "$status" -eq 0 ]
  cat "$F"
  grep -qx 'instances: {}' "$F"; grep -qx '  # the first' "$F"; grep -qx '# the end' "$F"
  "$CTM" -q apply acme -y
  "$CTM" instance create acme web1 --image debian-13 --cores 1 --memory 512M --disk 10G --tenant-keys
  cat "$F"
  grep -q '# the end' "$F"; grep -q '# after the second' "$F"
}

@test "instance remove: one never made, a map on one line, a removal an apply did not finish" {
  tenant acme 1 '{web1: {image: debian-13, cores: 1, memory: 256M, disk: 5G}, web2: {image: debian-13, cores: 1, memory: 256M, disk: 5G}} # both'
  go instance remove acme web2 --json
  [ "$(res .made)" = false ]
  [ "$(cat "$F")" = 'instances: {web1: {image: debian-13, cores: 1, memory: 256M, disk: 5G}} # both' ]
  go instance list acme --json; [ "$(yq -p=json -oy 'length' <<< "$output")" = 1 ]
  "$CTM" -q apply acme -y
  "$CTM" instance remove acme web1
  FAKE_TOFU_FAIL=apply go apply acme -y; [ "$status" -eq 1 ]
  listed web1 "running removed"
  # nor when the cluster is not asked
  kill "$PVE_PID"; wait "$PVE_PID" 2>/dev/null || true
  listed web1 "unknown removed"
}

@test "power: how a guest is is asked of its node: the pool's word is seconds old" {
  tenant acme 1
  "$CTM" -q apply acme -y
  # as Proxmox is just after a down: the pool still says running
  "$CTM" -q instance down acme web1
  pve_set ".vms[\"$VM\"].said = \"running\""
  listed web1 "stopped stopped"
  go test acme; [ "$status" -eq 0 ]
  go instance up acme web1 --json
  [ "$status" -eq 0 ]; [ "$(res .acted)" = true ]; [ "$(guest .status)" = running ]
  # and just after an up
  pve_set ".vms[\"$VM\"].said = \"stopped\""
  listed web1 "running running"
  go test acme; [ "$status" -eq 0 ]
  go instance down acme web1 --json
  [ "$status" -eq 0 ]; [ "$(guest .status)" = stopped ]
}
