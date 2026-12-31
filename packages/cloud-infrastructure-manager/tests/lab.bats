#!/usr/bin/env bats
# A nested lab's boot and shutdown (sh/lab.sh, sh/cmd/lab.sh, roles/nested_lab), offline: a site whose
# nodes and NAS are pmm's machines at loopback addresses, with stand-ins for pmm, pcm, ip, findmnt and
# systemctl. The units themselves, ordered by a real systemd through a boot and a shutdown, are
# tests/linux/boot.
#
#   bats packages/cloud-infrastructure-manager/tests/lab.bats </dev/null

bats_require_minimum_version 1.5.0
load helper
unset ANFS_JOB _ANFS_JOB_SAID

setup() {
  CIM="$BATS_TEST_DIRNAME/../home/.local/bin/cim"
  CIM_LIB="$(cd "$BATS_TEST_DIRNAME/../home/.local/lib/anfs/tools/cim" && pwd -P)"
  local lib="${ANFS_TEST_LIB:-${ANFS_LIB:-$(a=$(command -v anfs) && a=$(readlink -f "$a") && echo "${a%/*/*}/lib/anfs")}}"
  [[ -f "$lib/bash.sh" && -f "$lib/table.sh" && -f "$lib/cli.sh" ]] || skip "anfs's libraries are not installed at $lib"
  T="$BATS_TEST_TMPDIR"
  mkdir -p "$T/home" "$T/bin" "$T/pcm" "$T/run"
  ln -s "$(cd "$lib" && pwd -P)" "$T/home/.anfs-lib"
  export ANFS_LIB="$(cd -P "$T/home/.anfs-lib" && pwd)"
  export T HOME="$T/home"
  export XDG_CONFIG_HOME="$HOME/.config" XDG_DATA_HOME="$HOME/.local/share" XDG_STATE_HOME="$HOME/.local/state" XDG_CACHE_HOME="$HOME/.cache"
  unset ANFS_CIM_SITE ANFS_CIM_LIB_HOME ANFS_CIM_CONFIG_HOME ANFS_CIM_DATA_HOME ANFS_CIM_STATE_HOME ANFS_CIM_CACHE_HOME ANFS_SPACE ANFS_DEBUG ANFS_JSON
  export ANFS_LOG=off ANFS_EVENT_LOG=off _ANFS_TABLE=tsv ANFS_CIM_SITES_DIR="$HOME/sites"
  export _CIM_RUNTIME_DIR="$T/cim-run" _CIM_LAB_RUN="$T/run"
  export _CIM_LAB_NETWORK_WAIT=1 _CIM_LAB_NAS_WAIT=1 _CIM_LAB_MOUNT_WAIT=5 _CIM_LAB_SERVICE_WAIT=2 _CIM_LAB_SSH_PORT=2022
  stubs
  lab_site
  export PATH="$T/bin:$PATH"
}

teardown() {
  [[ ! -f "$T/listener" ]] || kill "$(cat "$T/listener")" 2>/dev/null || true
  cim_test_reap_agents
}

# Every call of a stand-in is a line of $T/calls. A machine is $T/pmm/<project>/<machine>, its status in it
stubs() {
  cat > "$T/bin/pmm" <<'SH'
#!/usr/bin/env bash
f="$2" cmd="$3" name="${4:-}"; p="$(basename "$(dirname "$f")")"
[[ "$cmd" == list ]] || echo "pmm $cmd $name" >> "$T/calls"
s="$T/pmm/$p/$name"
case "$cmd" in
  list) out=""
    for m in "$T/pmm/$p"/*; do out+="${out:+,}{\"name\":\"$p/${m##*/}\",\"status\":\"$(cat "$m")\"}"; done
    echo "[$out,{\"name\":\"elsewhere\",\"status\":\"running\"}]" ;;
  up) [[ ! -f "$T/pmm-fails-$name" ]] || { echo "no ssh" >&2; exit 1; }
    echo running > "$s" ;;
  down) sleep "${STUB_DOWN_SECONDS:-0}"; echo stopped > "$s"; echo "pmm $name is down" >> "$T/calls" ;;
esac
SH
  # a service that runs is $T/pcm/<name>, podman's word for its containers in it
  cat > "$T/bin/pcm" <<'SH'
#!/usr/bin/env bash
cmd="$1"; shift; name="${*: -1}"; [[ "$cmd" != ps ]] || name="$1"
[[ "$cmd" == ps ]] || echo "pcm $cmd $*" >> "$T/calls"
case "$cmd" in
  ps) if [[ -f "$T/pcm/$name" ]]; then printf '[{"name":"%s","status":"%s"}]\n' "$name" "$(cat "$T/pcm/$name")"; else echo '[]'; fi ;;
  up) [[ ! -f "$T/pcm-fails-$name" ]] || exit 1; echo "${STUB_PCM_STATUS:-Up 2 seconds (healthy)}" > "$T/pcm/$name" ;;
  down) rm -f "$T/pcm/$name" ;;
esac
SH
  # the host's addresses are lines of $T/addresses, "<what is asked for>"
  cat > "$T/bin/ip" <<'SH'
#!/usr/bin/env bash
grep -qxF -- "${*: -1}" "$T/addresses" && echo "3: br inet x"; exit 0
SH
  printf '#!/usr/bin/env bash\ngrep -qxF -- "${*: -1}" "$T/mounted" 2>/dev/null\n' > "$T/bin/findmnt"
  # looking into an automount mounts it
  cat > "$T/bin/ls" <<'SH'
#!/usr/bin/env bash
[[ "$*" == "-d /mnt/"*"/." ]] || exec /usr/bin/ls "$@"
echo "ls ${*: -1}" >> "$T/calls"; [[ -f "$T/mount-fails" ]] || { p="${*: -1}"; echo "${p%/.}" >> "$T/mounted"; }
SH
  printf '#!/usr/bin/env bash\necho "systemctl $*" >> "$T/calls"\n[[ "$*" != *is-enabled* ]] || echo enabled\n' > "$T/bin/systemctl"
  chmod +x "$T"/bin/*
  : > "$T/calls"
}

# lab2's shape: a backplane, three nodes and a NAS that are pmm's, DNS, OpenBao with its snapshots on the NAS
lab_site() {
  local d="$HOME/sites/lab"
  SITE="$d"
  mkdir -p "$d/inventory/group_vars" "$d/pmm/pve" "$d/pmm/truenas" "$T/pmm/pve" "$T/pmm/truenas"
  printf 'name: a lab\n' > "$d/site.yml"
  printf 'lan_cidr: 127.0.40.0/24\nstorage_cidr: 127.0.41.0/24\nsite_domain: lab.internal\nlan_dhcp_pool: 127.0.40.128-127.0.40.254\n' > "$d/inventory/group_vars/all.yml"
  cat > "$d/inventory/hosts.yml" <<'YML'
all:
  hosts:
    pve1: {mac_address: "52:54:00:40:00:0b", target_ip: 127.0.40.11, role: node, os: proxmox}
    pve2: {mac_address: "52:54:00:40:00:0c", target_ip: 127.0.40.12, role: node, os: proxmox}
    host1:
      mac_address: "52:54:00:40:00:01"
      target_ip: 127.0.40.1
      role: backplane
      os: debian
      nfs_mounts: {/mnt/nas/snap-shots: nas/snapshots, /mnt/other: "192.0.2.9:/x"}
YML
  cat > "$d/services.yml" <<'YML'
nas: {kind: truenas, address: 127.0.40.20, storage_address: 127.0.41.20, pool: {name: tank}, shares: {snapshots: {storage: false}}}
openbao: {kind: pcm-openbao, host: host1, listen: 127.0.40.1, snapshots: /mnt/nas/snap-shots/openbao}
dns: {kind: pcm-dnsmasq, host: host1}
telemetry: {kind: pcm-telemetry, host: host1}
YML
  cat > "$d/pmm/pve/pmm.yml" <<'YML'
name: pve
machines:
  pve1: {image: anfs/proxmox, networks: {mgmt: {ipv4_address: 127.0.40.11}}}
  pve2: {image: anfs/proxmox, networks: {mgmt: {ipv4_address: 127.0.40.12}}, depends_on: [pve1]}
  scratch: {image: debian-13, networks: {mgmt: {ipv4_address: 127.0.40.99}}}
YML
  cat > "$d/pmm/truenas/pmm.yml" <<'YML'
machines:
  truenas: {image: anfs/truenas, networks: {ring: {ipv4_address: 127.0.41.20}, mgmt: {ipv4_address: 127.0.40.20}}}
YML
  echo stopped | tee "$T/pmm/pve/pve1" "$T/pmm/pve/pve2" "$T/pmm/pve/scratch" > "$T/pmm/truenas/truenas"
  printf '127.0.40.0/24\n127.0.41.0/24\n127.0.40.1\n' > "$T/addresses"
  # telemetry was never applied
  applied nas openbao dns
}

applied() {
  local e d="$XDG_STATE_HOME/anfs/tools/cim/sites/lab/entries/services"
  mkdir -p "$d"
  for e in "$@"; do echo "applied 1 test" > "$d/$e.state"; done
}

# What answers: <address>:<port>...
listening() {
  python3 - "$@" > /dev/null 2>&1 3>&- <<'PY' &
import socket, sys, time
s = [socket.create_server((a.split(":")[0], int(a.split(":")[1]))) for a in sys.argv[1:]]
time.sleep(120)
PY
  echo $! > "$T/listener"
  sleep 0.5
}
all_answer() { listening 127.0.41.20:2049 127.0.40.11:2022 127.0.40.12:2022; }

# bats lets a `! command` that fails pass
not() { if "$@"; then return 1; fi; }

lab() { cd "$SITE" && run "$CIM" __lab "$@"; }
boot() { local s; for s in network services nas mounts machines nas-services; do lab up "$s"; [ "$status" -eq 0 ] || { echo "$s: $output"; false; }; done; }

lib() {
  run bash -c 'set -euo pipefail
    source "$HOME/.anfs-lib/bash.sh"; source "$HOME/.anfs-lib/paths.sh"
    source "$_ANFS_LIB_DIR/log.sh"; source "$_ANFS_LIB_DIR/cli.sh"; source "$_ANFS_LIB_DIR/table.sh"
    CLI_TOOL=xm ANFS_CIM_LIB_HOME="'"$CIM_LIB"'" _CIM_VERSION=0
    source "$ANFS_CIM_LIB_HOME/sh/cim.sh"
    cim_site lab; '"$1"
}

@test "a lab is told from the site's files: the machines at its hosts' addresses, the mounts of its own NAS, the services applied" {
  lib 'cim_lab_json; cim_lab_machines | tr "$ANFS_US" " "; cim_lab_mounts | tr "$ANFS_US" " "; cim_lab_services | tr "$ANFS_US" "|"'
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$output" = "{\"host\":\"host1\",\"mounts\":[\"/mnt/nas/snap-shots\"]}
$SITE/pmm/pve/pmm.yml pve1 127.0.40.11 node
$SITE/pmm/pve/pmm.yml pve2 127.0.40.12 node
$SITE/pmm/truenas/pmm.yml truenas 127.0.41.20 nas
/mnt/nas/snap-shots 127.0.41.20
openbao|127.0.40.1|/mnt/nas/snap-shots
dnsmasq|127.0.40.1|" ] || { echo "$output"; false; }
  # its part of a fingerprint: the backplane's alone
  lib 'cim_lab_host_fp host1; cim_lab_host_fp pve1'
  [ "$output" = $'{"host":"host1","mounts":["/mnt/nas/snap-shots"]}\n-' ] || { echo "$output"; false; }
  # a NAS not applied yet: nothing mounted from it
  rm "$XDG_STATE_HOME/anfs/tools/cim/sites/lab/entries/services/nas.state"
  lib 'cim_lab_json'
  [ "$output" = '{"host":"host1","mounts":[]}' ]
}

@test "a site on metal, and a backplane alone, are no lab" {
  rm -r "$SITE/pmm"
  lib 'cim_lab_json; cim_lab_host_fp host1'
  [ "$output" = $'{}\n-' ] || { echo "$output"; false; }
  # a pmm project that has none of the site's hosts is somebody's own
  mkdir -p "$SITE/pmm/x"
  printf 'machines:\n  a: {image: debian-13}\n  b: {image: debian-13, networks: {n: {ipv4_address: 127.0.40.77}}}\n  c: {networks: [n]}\n' > "$SITE/pmm/x/pmm.yml"
  lib 'cim_lab_json'
  [ "$output" = '{}' ] || { echo "$output"; false; }
  # no services.yml, no backplane of Debian's
  rm "$SITE/services.yml"; yq -i '.all.hosts.host1.os = "raspios"' "$SITE/inventory/hosts.yml"
  lib 'cim_lab_json; cim_lab_machines; cim_lab_mounts; cim_lab_services'
  [[ "$status" -eq 0 && "$output" = '{}' ]] || { echo "$output"; false; }
}

@test "a boot: DNS, the NAS, its mount, the nodes, OpenBao; what the person has beside them is left; the end says it is up" {
  all_answer
  boot
  [ "$(grep -v systemctl "$T/calls")" = "pcm up dnsmasq
pmm up truenas
ls /mnt/nas/snap-shots/.
pmm up pve1
pmm up pve2
pcm up openbao" ] || { cat "$T/calls"; false; }
  [ "$(cat "$T/pmm/pve/scratch")" = stopped ]
  # podman's own restart of the other containers, last
  [[ "$(tail -n1 "$T/calls")" == "systemctl --user --no-block start podman-restart.service" && -e "$T/run/services" ]]
  lab up end
  [[ "$status" -eq 0 && "$output" == "the lab is up" ]] || { echo "$output"; false; }
}

@test "a lab that runs already is taken over as it is: nothing is made again" {
  all_answer
  echo running | tee "$T/pmm/pve/pve1" "$T/pmm/pve/pve2" > "$T/pmm/truenas/truenas"
  echo "Up 2 days (healthy)" > "$T/pcm/openbao"; echo "Up 2 days" > "$T/pcm/dnsmasq"; echo /mnt/nas/snap-shots > "$T/mounted"
  boot
  not grep '^pcm' "$T/calls"
}

@test "the NAS does not come: the nodes and DNS do, OpenBao is not started on a mount that would hang, and the end says why, 1" {
  listening 127.0.40.11:2022 127.0.40.12:2022
  touch "$T/pmm-fails-truenas"
  boot
  not grep -q '^ls' "$T/calls"
  # nor by podman, from its containers of before a crash
  grep -qx 'pcm down -f openbao' "$T/calls"
  not grep -q 'pcm up openbao' "$T/calls"
  [[ "$(cat "$T/pmm/pve/pve2")" == running && -f "$T/pcm/dnsmasq" ]]
  lab up end
  [ "$status" -eq 1 ]
  [[ "$output" == *"nas: the machine truenas did not come up: pmm -f ~/sites/lab/pmm/truenas/pmm.yml logs truenas"* ]] || { echo "$output"; false; }
  [[ "$output" == *"nas: the NAS does not serve NFS at 127.0.41.20 after 1 s"* ]]
  [[ "$output" == *"mounts: /mnt/nas/snap-shots is not mounted from 127.0.41.20"* ]]
  [[ "$output" == *"nas-services: openbao was not started: /mnt/nas/snap-shots is not mounted"* ]]
  [[ "$output" != *machines* && "$output" != *$'\n'services* ]]
  # put right, and tried again: what failed is forgotten
  rm "$T/pmm-fails-truenas"; kill "$(cat "$T/listener")"; all_answer
  boot; lab up end
  [[ "$status" -eq 0 && -f "$T/pcm/openbao" ]] || { echo "$output"; false; }
}

@test "each failure is said where it is: no network, a node, a node that only seems up, a service that is not well, a step that never ended" {
  listening 127.0.41.20:2049
  _CIM_LAB_SSH_PORT=2023
  : > "$T/addresses"; touch "$T/pmm-fails-pve1"
  # pve2's 30 s for ssh, once pmm says it is up
  boot
  lab up end
  [[ "$output" == *"network: the host has no address in the lab's 127.0.40.0/24 after 1 s"*"network: the host has no address in the lab's 127.0.41.0/24"* ]] || { echo "$output"; false; }
  [[ "$output" == *"services: dnsmasq was not started: the host does not have its address, 127.0.40.1"* ]]
  [[ "$output" == *"machines: the machine pve1 did not come up"*"machines: pmm says the machine pve2 is up, and 127.0.40.12 does not answer on ssh"* ]]
  printf '127.0.40.0/24\n127.0.41.0/24\n127.0.40.1\n' > "$T/addresses"
  STUB_PCM_STATUS="Up 9 seconds (unhealthy)" lab up nas-services
  touch "$T/pcm-fails-dnsmasq"
  lab up services
  rm "$T/run/network.ended"
  lab up end
  [[ "$status" -eq 1 && "$output" == *"network: it did not end: journalctl -b -u cim-lab-network"* ]] || { echo "$output"; false; }
  [[ "$output" == *"services: pcm up dnsmasq failed: journalctl -u cim-lab-services"* && "$output" == *"nas-services: openbao runs and is not well: pcm logs openbao"* ]] || { echo "$output"; false; }
}

@test "a machine that was never made is not a boot's to make" {
  all_answer
  echo defined | tee "$T/pmm/pve/pve2" > "$T/pmm/truenas/truenas"
  lab up nas; lab up machines
  [ "$(cat "$T/calls")" = "pmm up pve1" ] || { cat "$T/calls"; false; }
}

@test "a shutdown: OpenBao, the nodes at once, the NAS, DNS; what is down already is left" {
  local start
  echo running | tee "$T/pmm/pve/pve1" "$T/pmm/pve/pve2" > "$T/pmm/truenas/truenas"
  echo "Up 2 days (healthy)" > "$T/pcm/openbao"; echo "Up 2 days" > "$T/pcm/dnsmasq"
  lab down nas-services
  start=$SECONDS
  STUB_DOWN_SECONDS=2 lab down machines
  (( SECONDS - start < 4 ))
  lab down nas; lab down services
  [ "$(sed '/^pmm pve. is down/d; /^pmm down pve/d' "$T/calls")" = "pcm down -f openbao
pmm down truenas
pmm truenas is down
pcm down -f dnsmasq" ] || { cat "$T/calls"; false; }
  # both asked before either was down
  [[ "$(sed -n 2,3p "$T/calls" | sort)" == $'pmm down pve1\npmm down pve2' ]] || { cat "$T/calls"; false; }
  : > "$T/calls"
  lab down nas-services; lab down machines; lab down nas; lab down services
  [ ! -s "$T/calls" ]
}

@test "a machine that does not stop is let go of at the limit, and the step ends well" {
  echo running > "$T/pmm/truenas/truenas"
  STUB_DOWN_SECONDS=20 _CIM_LAB_MACHINE_STOP=1 lab down nas
  [[ "$status" -eq 0 && "$output" == *"the machine truenas was not stopped cleanly"* ]] || { echo "$output"; false; }
}

@test "__lab is the units' alone: no other step, not in cim's help" {
  lab up everything
  [ "$status" -eq 64 ]
  lab down mounts
  [ "$status" -eq 64 ]
  run "$CIM" help
  [[ "$output" != *__lab* ]]
}

@test "a mount's unit is named as systemd names it" {
  run python3 -c 'import sys; sys.path.insert(0, sys.argv[1]); sys.dont_write_bytecode = True
from nested_lab import nested_lab_mount as m
print(m("/mnt/nas/snap-shots"), m("/mnt//a.b/"), m("/.x/é"))' "$CIM_LIB/ansible/roles/nested_lab/filter_plugins"
  [ "$output" = 'mnt-nas-snap\x2dshots.mount mnt-a.b.mount \x2ex-\xc3\xa9.mount' ] || { echo "$output"; false; }
}

# The role run for real, its files in the test's directory, systemctl a stand-in ($T/timer, $T/state)
role() {
  local venv ans="$CIM_LIB/ansible"
  venv="${CIM_TEST_VENV:-$(getent passwd "$(id -un)" | cut -d: -f6)/.local/share/anfs/tools/cim/venv}"
  [[ -x "$venv/bin/ansible-playbook" ]] || skip "no cim venv at $venv (cim setup, or CIM_TEST_VENV)"
  cat > "$T/bin/systemctl" <<'SH'
#!/usr/bin/env bash
echo "systemctl $*" >> "$T/calls"
case "$*" in
  "is-enabled cim-lab.timer") cat "$T/timer" 2>/dev/null || { echo not-found; exit 1; } ;;
  "show -P ActiveState cim-lab.service") cat "$T/state" 2>/dev/null || echo inactive ;;
  "enable cim-lab.timer") echo enabled > "$T/timer" ;;
  "disable --now cim-lab.timer") rm "$T/timer" ;;
  "start cim-lab.service"|"restart cim-lab.service") if [[ -f "$T/lab-fails" ]]; then echo failed > "$T/state"; exit 1; fi; echo active > "$T/state" ;;
esac
SH
  mkdir -p "$SITE/inventory" "$T/units"
  printf -- '- hosts: host1\n  gather_facts: false\n  tasks:\n    - ansible.builtin.include_role: {name: nested_lab, tasks_from: "{{ tf }}"}\n' > "$T/p.yml"
  printf 'all: {hosts: {host1: {ansible_connection: local, ansible_python_interpreter: "%s/bin/python"}}}\n' "$venv" > "$SITE/inventory/one.yml"
  export ANSIBLE_CONFIG="$ans/ansible.cfg" ANSIBLE_COLLECTIONS_PATH="$venv" ANSIBLE_ROLES_PATH="$ans/roles" PYTHONDONTWRITEBYTECODE=1 PYTHONWARNINGS=ignore ANSIBLE_LOCALHOST_WARNING=false
  : > "$T/calls"
  PLAY=("$venv/bin/ansible-playbook" -i "$SITE/inventory/one.yml" -e "nested_lab_units=$T/units" -e "nested_lab_unmount=$T/libexec/cim-lab-unmount"
    -e "nested_lab_run=$T/run" -e "@$T/vars.json" "$T/p.yml")
  printf '{"cim_lab": %s}\n' "${1:-{\"host\": \"host1\", \"mounts\": [\"/mnt/nas/snap-shots\"]\}}" > "$T/vars.json"
}

@test "the role: the units made, enabled and started; again changes nothing; a plan changes nothing and says so" {
  role
  run "${PLAY[@]}" -e tf=main --check --diff
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"cim-lab.timer: not-found; cim-lab.service: inactive"* && -z "$(/usr/bin/ls "$T/units")" ]] || { echo "$output"; false; }
  not grep -E 'start|enable |reload' "$T/calls"
  run "${PLAY[@]}" -e tf=main
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$(cd "$T/units" && find . -type f | sort | paste -sd' ')" = "./cim-lab-machines.service ./cim-lab-mounts.service ./cim-lab-nas-services.service ./cim-lab-nas.service ./cim-lab-network.service ./cim-lab-services.service ./cim-lab.service ./cim-lab.timer ./mnt-nas-snap\x2dshots.mount.d/cim-lab.conf ./session-.scope.d/cim-lab.conf" ] || { find "$T/units" -type f; false; }
  grep -qx "ExecCondition=/usr/bin/test -e $T/run/services" "$HOME/.config/systemd/user/podman-restart.service.d/cim-lab.conf"
  grep -qx 'ExecStop=/usr/bin/env cim __lab down machines' "$T/units/cim-lab-machines.service"
  grep -qx "ExecStop=+$T/libexec/cim-lab-unmount /mnt/nas/snap-shots" "$T/units/cim-lab-mounts.service"
  grep -qx 'After=mnt-nas-snap\\x2dshots.mount' "$T/units/cim-lab-mounts.service"
  not grep -q ExecStop "$T/units/cim-lab-network.service"
  grep -qx "WorkingDirectory=$SITE" "$T/units/cim-lab-nas.service"
  grep -q "^Environment=PATH=$HOME/.local/share/anfs/extensions/.local/bin:$HOME/.local/bin:" "$T/units/cim-lab-nas.service"
  [ -x "$T/libexec/cim-lab-unmount" ]
  not grep -E 'systemctl (stop|restart)' "$T/calls"
  run "${PLAY[@]}" -e tf=verify
  [[ "$status" -eq 0 && "$output" == *"the lab comes back after a reboot, and is up"* ]] || { echo "$output"; false; }
  : > "$T/calls"
  run "${PLAY[@]}" -e tf=main
  [[ "$output" =~ changed=0 ]] || { echo "$output"; false; }
  not grep -E 'start|enable |reload' "$T/calls"
}

@test "the role: a lab that did not all come up is said by the checks, and tried again by an apply without stopping anything" {
  role
  touch "$T/lab-fails"; echo "the machine truenas did not come up" > "$T/run/nas.failed"; echo "nas: the machine truenas did not come up" > "$T/run/end"
  run "${PLAY[@]}" -e tf=main
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$(grep -E 'start|reload cim' "$T/calls")" = "systemctl start cim-lab.service
systemctl reload cim-lab-nas.service
systemctl restart cim-lab.service" ] || { cat "$T/calls"; false; }
  run "${PLAY[@]}" -e tf=verify
  [[ "$status" -ne 0 && "$(tr -s ' \n' ' ' <<< "$output")" == *"the lab did not all come up: nas: the machine truenas did not come up. Once put right: cim host apply host1 tries it again"* ]] || { echo "$output"; false; }
  echo activating > "$T/state"
  run "${PLAY[@]}" -e tf=verify
  [[ "$status" -ne 0 && "$output" == *"the lab is still coming up"* ]]
  rm "$T/timer"
  run "${PLAY[@]}" -e tf=verify
  [[ "$status" -ne 0 && "$output" == *"cim-lab.timer is not enabled"* ]]
}

@test "the role: no lab, nothing made; a lab no more, its units taken away and nothing stopped" {
  role '{}'
  run "${PLAY[@]}" -e tf=main
  [[ "$status" -eq 0 && "$output" =~ changed=0 && -z "$(/usr/bin/ls "$T/units")" && ! -s "$T/calls" ]] || { echo "$output"; false; }
  role
  "${PLAY[@]}" -e tf=main > /dev/null
  role '{}'
  run "${PLAY[@]}" -e tf=main
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ -z "$(find "$T/units" -name 'cim-lab*' -type f | grep -v mount.d)" ]
  [ ! -e "$HOME/.config/systemd/user/podman-restart.service.d/cim-lab.conf" ]
  not grep -E 'systemctl (stop|restart)' "$T/calls"
}

@test "every play gets the lab, and the backplane alone runs the role" {
  local s="$CIM_LIB/ansible/playbooks/site.yml" v="$CIM_LIB/ansible/playbooks/host-verify.yml"
  [ "$(yq '.[] | select(.name | test("The lab on this host")) | [.hosts, .become, .tasks[0]["ansible.builtin.include_role"].name] | join(" ")' "$s")" = "backplane true nested_lab" ]
  [ "$(yq '.[] | select(.name | test("The lab on this host")) | [.hosts, .tasks[0]["ansible.builtin.include_role"].tasks_from] | join(" ")' "$v")" = "backplane verify" ]
  lib 'cim_playbook_line; cat "$(cim_lab_vars)"'
  [[ "$output" == *"-e @~/.local/state/anfs/tools/cim/sites/lab/lab.json "* && "$output" == *'"host": "host1"'* ]] || { echo "$output"; false; }
}

@test "the unmount: a mount in good order; one whose NAS is gone is let go of; one not mounted is left" {
  local s="$T/cim-lab-unmount"
  sed 's/{{.*}}//' "$CIM_LIB/ansible/roles/nested_lab/templates/unmount.sh.j2" > "$s"
  printf '#!/usr/bin/env bash\necho "umount $*" >> "$T/calls"\n[[ "$*" != /mnt/gone ]] || exit 32\n' > "$T/bin/umount"
  chmod +x "$T/bin/umount"
  printf '/mnt/a\n/mnt/gone\n' > "$T/mounted"
  run sh "$s" /mnt/a /mnt/none /mnt/gone
  [[ "$status" -eq 0 && "$output" == *"/mnt/gone: not unmounted in good order"* ]] || { echo "$output"; false; }
  [ "$(cat "$T/calls")" = $'umount /mnt/a\numount /mnt/gone\numount -f -l /mnt/gone' ]
}
