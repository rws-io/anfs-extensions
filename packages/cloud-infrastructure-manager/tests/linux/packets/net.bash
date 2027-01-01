# The bench's machines, each a network namespace: c a machine on 172.31.3.0/24, u the gateway, n a
# neighbour on the site's network, h the site's host, p a Proxmox node, s the NAS, r1 r2 the routers, a1
# a2 (the tenant demo) and b1 (acme) VMs, k a container on a1 (container_up); sw holds the switches. The
# host's and the routers' files are what cim makes: the role's, by Ansible, and the router kind's, by
# OpenTofu; cim itself fills the routers.
W=/bench
LABBR=pmm-lab_mgmt   # the lab's bridge, named as pmm names it (a - to be escaped in its unit's name)
WIRE="$BATS_TEST_DIRNAME/wire.py"

N() { local ns=$1; shift; nsenter --net="/run/netns/$ns" "$@"; }
# A command in a machine that has its own /run and /etc/cim: h, r1, r2
M() { local m=$1; shift; nsenter -t "$(cat "$W/$m/pid")" -m -n "$@"; }

# <bridge> <its namespace> <machine> <interface> [address]
port() {
  local b=$1 at=$2 ns=$3 i=$4 a=${5:-} v
  v="v$(printf '%s' "$b$ns" | cksum | cut -c1-8)"
  ip link add name "$v" type veth peer name "x$v"
  ip link set "$v" netns "$at"; ip link set "x$v" netns "$ns"
  N "$at" ip link set "$v" master "$b"; N "$at" ip link set dev "$v" up
  N "$ns" ip link set "x$v" name "$i"; N "$ns" ip link set dev "$i" up
  [[ -z "$a" ]] || N "$ns" ip addr add "$a" dev "$i"
  [[ "$b" != "$LABBR" ]] || echo "$v" >> "$W/labports"
}

net_up() {
  local n i x
  for n in c u n h p s r1 r2 a1 a2 b1 sw; do ip netns add "$n"; N "$n" ip link set lo up; done
  for n in lan3 lan1 ta tb; do N sw ip link add name "$n" type bridge; N sw ip link set dev "$n" up; done
  N h ip link add name "$LABBR" type bridge; N h ip link set dev "$LABBR" up; N h ip addr add 10.40.101.1/24 dev "$LABBR"
  port lan3 sw c eth0 172.31.3.9/24; N c ip route add default via 172.31.3.1
  port lan3 sw u l3 172.31.3.1/24; port lan1 sw u l1 172.31.1.1/24
  port lan1 sw n eth0 172.31.1.50/24; N n ip route add default via 172.31.1.1
  port lan1 sw h card 172.31.1.102/24; N h ip route add default via 172.31.1.1
  port "$LABBR" h p eth0 10.40.101.11/24; N p ip route add default via 10.40.101.1
  port "$LABBR" h s eth0 10.40.101.20/24; N s ip route add default via 10.40.101.1
  for i in 1 2; do port "$LABBR" h "r$i" lan; port ta sw "r$i" leg1; port tb sw "r$i" leg2; done
  port ta sw a1 eth0 10.43.1.11/24; port ta sw a2 eth0 10.43.1.12/24; port tb sw b1 eth0 10.43.2.11/24
  # demo's VMs know their network's mtu, as cloud-init tells them; b1 does not (the leg's is 1400)
  for i in a1 a2; do N "$i" ip link set eth0 mtu 1450; done
  N a1 ip route add default via 10.43.1.1; N a2 ip route add default via 10.43.1.1; N b1 ip route add default via 10.43.2.1
  for x in u r1 r2; do N "$x" sysctl -qw net.ipv4.ip_forward=1; done
  # a neighbour that is after the lab: routes to it by way of the site's host
  for x in 10.40.101.0/24 10.43.0.0/16; do N n ip route add "$x" via 172.31.1.102; N u ip route add "$x" via 172.31.1.102; done
  mkdir -p /etc/cim /etc/keepalived; touch /etc/nftables.conf /etc/keepalived/keepalived.conf
}

# A machine starts: its /run empty, its disk ($W/<m>) as it was
machine_up() {
  local m=$1 i
  mkdir -p "$W/$m/cim"
  nsenter --net="/run/netns/$m" unshare -m --propagation private bash -c '
    d=$1; mount -t tmpfs t /run; mount --bind "$d/cim" /etc/cim
    [ ! -f "$d/nftables.conf" ] || { mount --bind "$d/nftables.conf" /etc/nftables.conf; mount --bind "$d/keepalived.conf" /etc/keepalived/keepalived.conf; }
    echo $$ > "$d/pid"; exec sleep infinity' x "$W/$m" >/dev/null 2>&1 3>&- &
  for i in {1..50}; do [[ ! -s "$W/$m/pid" ]] || break; sleep 0.1; done
}

router_up() {
  machine_up "$1"
  M "$1" nft -f /etc/nftables.conf
  M "$1" keepalived -n -l -f /etc/keepalived/keepalived.conf > "$W/$1/keepalived.log" 2>&1 3>&- &
}

# A router's power is cut: its rules, connections and shared addresses are gone; its disk is not
router_down() {
  local i ns
  ns="$(readlink "/proc/$(cat "$W/$1/pid")/ns/net")"
  for i in $(pgrep keepalived); do [[ "$(readlink "/proc/$i/ns/net")" != "$ns" ]] || kill -9 "$i"; done
  kill -9 "$(cat "$W/$1/pid")"; : > "$W/$1/pid"
  N "$1" nft flush ruleset; N "$1" conntrack -F >/dev/null 2>&1
  for i in lan leg1 leg2; do N "$1" ip addr flush dev "$i"; done
  router_addresses "$1"
}

router_addresses() {
  local n="router${1#r}" i a
  while read -r i a; do N "$1" ip link set "$i" mtu "$a"; done \
    < <(jq -r --arg n "$n" '.network[$n].ethernets | to_entries[] | "\(.key) \(.value.mtu)"' "$W/router.json")
  while read -r i a; do N "$1" ip addr replace "$a" dev "$i"; done \
    < <(jq -r --arg n "$n" '.network[$n].ethernets | to_entries[] | .key as $i | .value.addresses[] | "\($i) \(.)"' "$W/router.json")
  N "$1" ip route replace default via 10.40.101.1
}

# Who holds the shared address: r1, r2, both ("r1 r2") or nobody
holder() { local r o=""; for r in r1 r2; do ! N "$r" ip -4 -o addr show dev lan | grep -q ' 10\.40\.101\.40/' || o+="${o:+ }$r"; done; echo "$o"; }
wait_holder() { local i; for i in {1..60}; do [[ "$(holder)" != "$1" ]] || return 0; sleep 0.25; done; echo "held by: $(holder), not $1"; return 1; }

# A container on a1, as Docker makes one: its network's mtu 1500 whatever the VM's is, masqueraded by the
# VM. And "fragmentation needed" lost on its way to the machine outside, as on the internet, and to it
container_up() {
  local x
  ip netns add k; N k ip link set lo up
  ip link add docker0 netns a1 type veth peer name eth0 netns k
  N a1 ip addr add 172.17.0.1/16 dev docker0; N a1 ip link set docker0 up
  N k ip addr add 172.17.0.2/16 dev eth0; N k ip link set eth0 up; N k ip route add default via 172.17.0.1
  N a1 sysctl -qw net.ipv4.ip_forward=1
  N a1 nft -f - <<< 'table ip docker { chain postrouting { type nat hook postrouting priority srcnat; ip saddr 172.17.0.0/16 oifname "eth0" masquerade; }; }'
  for x in c k; do
    N "$x" nft -f - <<< 'table ip lost { chain input { type filter hook input priority filter; icmp type destination-unreachable icmp code frag-needed counter drop; }; }'
    N "$x" sysctl -qw net.ipv4.tcp_timestamps=0   # so a segment is the mss, not 12 less
  done
}
lost() { N "$1" nft list chain ip lost input | sed -n 's/.*packets \([0-9]*\) .*/\1/p'; }

ask() { N "$1" python3 "$WIRE" ask "${@:2}"; }
# expect <what> <machine> <address> <port> [udp] [from A]
expect() { local want=$1 got; shift; got="$(ask "$@")"; [[ "$got" == "$want" ]] || { echo "$* : $got, not $want"; return 1; }; }
pings() { N "$1" ping -c 1 -W 1 "$2" >/dev/null 2>&1; }

# libvirt's own rules for the lab's network while its kind is nat (11.3's, as text)
libvirt_nat() {
  N h sysctl -qw net.ipv4.ip_forward=1   # libvirt's too, for a nat network
  N h nft -f - <<NFT
table ip libvirt_network {
  chain forward { type filter hook forward priority filter; policy accept;
    iifname "$LABBR" oifname "$LABBR" accept
    oifname "$LABBR" ip daddr 10.40.101.0/24 ct state established,related accept
    oifname "$LABBR" counter reject
    iifname "$LABBR" ip saddr 10.40.101.0/24 accept
    iifname "$LABBR" counter reject
  }
  chain postrouting { type nat hook postrouting priority srcnat; policy accept;
    ip saddr 10.40.101.0/24 ip daddr != 10.40.101.0/24 masquerade
  }
}
NFT
}

# The lab's network made anew, as libvirt does: the bridge gone, then there, with its machines on it
bridge_away() {
  # BindsTo: with the bridge gone systemd stops the unit
  [[ ! -s "$W/units/cim-public-path.service.pid" ]] || M h "$W/bin/systemctl" stop cim-public-path.service
  N h ip link del "$LABBR"
}
bridge_back() {
  local v
  N h ip link add name "$LABBR" type bridge; N h ip link set dev "$LABBR" up; N h ip addr add 10.40.101.1/24 dev "$LABBR"
  while read -r v; do N h ip link set "$v" master "$LABBR"; done < "$W/labports"
}

stubs() {
  mkdir -p "$W/bin"
  # systemd's part, as the units say it: enabled, and started and stopped by their Exec lines. A unit of
  # Type=exec has its ExecStart left running; a timer is only noted (tick runs its service); a service with
  # a User= has its own environment and runtime directory, and nothing it started outlives it
  cat > "$W/bin/systemctl" <<'SH'
#!/usr/bin/env bash
verb=$1; shift
d=/bench/units; mkdir -p "$d"
unit() { sed -n "s/^$2=-\{0,1\}//p" "/etc/systemd/system/$1"; }
halt() {
  [[ ! -s "$d/$1.pid" ]] || kill -- "-$(cat "$d/$1.pid")" 2>/dev/null
  : > "$d/$1.pid"; echo inactive > "$d/$1"
  while read -r l; do $l 2>/dev/null; done < <(unit "$1" ExecStopPost)
}
begin() {
  local env=() run
  while read -r l; do $l || return 1; done < <(unit "$1" ExecStartPre)
  if [[ "$1" == *.timer ]]; then echo active > "$d/$1"
  elif [[ "$(unit "$1" Type)" == exec ]]; then
    setsid $(unit "$1" ExecStart) > "$d/$1.log" 2>&1 3>&- < /dev/null &
    echo $! > "$d/$1.pid"; echo active > "$d/$1"
  elif [[ -n "$(unit "$1" User)" ]]; then
    mapfile -t env < <(unit "$1" Environment); run="/run/$(unit "$1" RuntimeDirectory)"
    mkdir -p "$run"; chmod 700 "$run"
    (cd "$(unit "$1" WorkingDirectory)" && env -i "${env[@]}" $(unit "$1" ExecStart)) > "$d/$1.log" 2>&1 3>&- < /dev/null; rc=$?
    pkill -f "ssh-agent -a $run"; echo "$rc" > "$d/$1.rc"
    [[ "$rc" == 0 || "$rc" == "$(unit "$1" SuccessExitStatus)" ]] && echo success > "$d/$1.result" || echo exit-code > "$d/$1.result"
  else
    while read -r l; do $l || return 1; done < <(unit "$1" ExecStart)
  fi
}
case "$verb" in
  is-enabled) for u in "$@"; do [[ -e "/etc/cim/.enabled.$u" ]] && echo enabled || echo disabled; done ;;
  is-active) cat "$d/$1" 2>/dev/null || echo inactive ;;
  show) case "$2" in Result) cat "$d/$3.result" 2>/dev/null || echo success ;; ExecMainStatus) cat "$d/$3.rc" 2>/dev/null || echo 0 ;; esac ;;
  enable) for u in "$@"; do touch "/etc/cim/.enabled.$u"; done; echo "enable $*" >> /bench/systemctl ;;
  disable) echo "disable $*" >> /bench/systemctl; echo inactive > "$d/$2" ;;
  start|restart|stop) echo "$verb $*" >> /bench/systemctl
    [[ "$verb" == start ]] || halt "$1"
    [[ "$verb" == stop ]] || begin "$1" ;;
esac
SH
  # ssh to a router's member: its command there, as the automation account's shell runs it. A member that
  # is down does not answer; nor does the one CUT names
  cat > "$W/bin/ssh" <<'SH'
#!/usr/bin/env bash
cmd="${*: -1}"
case "$*" in *"@10.40.101.41 "*) m=r1 ;; *"@10.40.101.42 "*) m=r2 ;; *) exit 255 ;; esac
[[ "$m" != "${CUT:-}" && -s "/bench/$m/pid" ]] || { echo "ssh: connect to host $m: No route to host" >&2; exit 255; }
exec nsenter -t "$(cat "/bench/$m/pid")" -m -n bash -c "$cmd"
SH
  printf '#!/usr/bin/env bash\n[[ "$1" != -n ]] || shift\nexec "$@"\n' > "$W/bin/sudo"
  chmod +x "$W/bin"/*
  # cim as the timer's unit finds it: in the account's home, with nothing of this test's environment. The
  # wrapper says what an installed cim knows by itself, where anfs's libraries are
  mkdir -p "$W/home/.local/bin"
  ln -s "$W/bin/ssh" "$W/bin/sudo" "$W/bin/systemctl" "$W/home/.local/bin/"
  cat > "$W/home/.local/bin/cim" <<SH
#!/usr/bin/env bash
export ANFS_LIB="$ANFS_TEST_LIB" ANFS_LOG=off ANFS_EVENT_LOG=off _CIM_WAIT=0
exec "$PKG/home/.local/bin/cim" "\$@"
SH
  chmod +x "$W/home/.local/bin/cim"
}

# The site lab, as cim reads it
site_make() {
  local d="$W/sites/lab"
  mkdir -p "$d/inventory/group_vars" "$W/home/.local/lib"
  printf 'name: lab\nenvironment: lab\n' > "$d/site.yml"
  cat > "$d/inventory/group_vars/all.yml" <<'YML'
site_domain: lab.internal
automation_user: ansible
lan_cidr: 10.40.101.0/24
lan_gateway: 10.40.101.1
lan_dns: [10.40.101.1]
ip_blocks: {routing: [40, 49], exposed: [150, 199], node: [10, 19]}
storage_cidr: 10.40.102.0/24
tenant_supernet: 10.43.0.0/16
public_block: 172.31.1.160/29
public_pools: {dynamic: 172.31.1.160/30, static: 172.31.1.164/30}
public_host: h
YML
  cat > "$d/inventory/hosts.yml" <<'YML'
all:
  hosts:
    h: {mac_address: "52:54:00:32:78:bd", target_ip: 10.40.101.1, role: backplane, os: debian}
    p: {mac_address: "52:54:00:40:65:0b", target_ip: 10.40.101.11, role: node, os: proxmox}
YML
  cat > "$d/network.yml" <<'YML'
router:
  kind: router
  image: {file_id: "local:import/r.qcow2"}
  members: {router1: {node: p}, router2: {node: q}}
  storage: {address: 172.31.1.167, to: 10.40.101.20}
  legs:
    - {name: demo, bridge: t430011, cidr: 10.43.1.0/24, vip: 1, first: 2}
    - {name: acme, bridge: t430012, cidr: 10.43.2.0/24, vip: 1, first: 2, mtu: 1400}
YML
}

# cim, on the site's host
cim() {
  M h env -i HOME="$W/home" PATH="$W/bin:$PATH" ANFS_LIB="$ANFS_TEST_LIB" ANFS_CIM_SITES_DIR="$W/sites" ANFS_CIM_SITE=lab \
    _CIM_RUNTIME_DIR="$W/cimrun" _CIM_WAIT=0 ANFS_LOG=off ANFS_EVENT_LOG=off _ANFS_TABLE=tsv CUT="${CUT:-}" "$PKG/home/.local/bin/cim" "$@"
}
cimlib() {
  M h env -i HOME="$W/home" PATH="$W/bin:$PATH" ANFS_LIB="$ANFS_TEST_LIB" ANFS_CIM_SITES_DIR="$W/sites" ANFS_CIM_SITE=lab \
    ANFS_CIM_LIB_HOME="$PKG/home/.local/lib/anfs/tools/cim" ANFS_LOG=off CUT="${CUT:-}" bash -c 'set -euo pipefail
      for f in bash paths log cli table; do source "$ANFS_LIB/$f.sh"; done; CLI_TOOL=x _CIM_VERSION=0
      source "$ANFS_CIM_LIB_HOME/sh/cim.sh"; cim_site lab; '"$1"
}

# The timer's service, as its timer starts it: what a minute brings
tick() { M h "$W/bin/systemctl" start cim-public-sync-lab.service; }

# A role, on the site's host. Usage: host_role [verify] [ansible-playbook argument...]; ROLE: another
# than public_host
host_role() {
  local from=main ans="$PKG/home/.local/lib/anfs/tools/cim/ansible"
  [[ "${1:-}" != verify ]] || { from=verify; shift; }
  cat > "$W/role.yml" <<YML
- hosts: h
  gather_facts: false
  tasks:
    - ansible.builtin.include_role: {name: ${ROLE:-public_host}, tasks_from: $from}
YML
  M h env PATH="$W/bin:$PATH" HOME="$W/home" ANSIBLE_CONFIG="$ans/ansible.cfg" ANSIBLE_ROLES_PATH="$ans/roles" ANSIBLE_LOCALHOST_WARNING=False \
    PYTHONDONTWRITEBYTECODE=1 ansible-playbook -i h, -c local -e "@$W/sites/lab/inventory/group_vars/all.yml" -e inventory_dir="$W/sites/lab/inventory" "$W/role.yml" "$@" </dev/null
}

# The router kind's files, by OpenTofu, from what cim gives it
router_render() {
  local wd k="$W/kinds" n
  mkdir -p "$k"
  cp -R "$PKG/home/.local/lib/anfs/tools/cim/kinds/." "$k/"; cp -R "$BATS_TEST_DIRNAME/render" "$k/render"
  wd="$(cimlib 'cim_entry_render network router; echo "$WD"' | tail -n1)"
  (cd "$k/render" && tofu init -backend=false -input=false >/dev/null &&
    tofu test -no-color -var-file="$wd/site.auto.tfvars.json" -var-file="$wd/entry.auto.tfvars.json" -var "out=$W/router.json") || return 1
  for n in 1 2; do
    mkdir -p "$W/r$n"
    jq -r ".files.router$n[\"/etc/nftables.conf\"]" "$W/router.json" > "$W/r$n/nftables.conf"
    jq -r ".files.router$n[\"/etc/keepalived/keepalived.conf\"]" "$W/router.json" > "$W/r$n/keepalived.conf"
    chmod 0640 "$W/r$n/keepalived.conf"
    router_addresses "r$n"
  done
  # what an apply leaves: where the members are
  cimlib 'STATE_WD="$SITE_STATE/tofu/network/router"; mkdir -p "$STATE_WD"; cim_lan_hosts_record "$(jq -c .outputs /bench/router.json)"'
}
