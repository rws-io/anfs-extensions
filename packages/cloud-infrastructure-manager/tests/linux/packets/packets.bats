#!/usr/bin/env bats
# The public addresses with real packets (rws-xno2): a nested lab in network namespaces (net.bash), its
# host and routers with the files cim makes, filled by cim. Root, in the privileged container of
# Containerfile (tests/linux/run packets). The tests go in order, each on what the one before left.
# systemd, libvirt and ssh's wire are stand-ins; the rules, routes, ARP, VRRP and connections are not.

bats_require_minimum_version 1.5.0
load net.bash

setup_file() {
  export PKG="$(cd "$BATS_TEST_DIRNAME/../../.." && pwd)"
  mkdir -p "$W/home" "$W/cimrun"; chmod 700 "$W/cimrun"
  net_up; stubs; site_make; machine_up h
  cim site key --generate
  # who listens: the VMs, the site's host (ssh, OpenBao, DNS), a node (Proxmox), the NAS, the client
  local x
  for x in a1 a2 b1; do N "$x" python3 "$WIRE" serve 22 443 7000 8050 8080 8100 9000 3>&- & done
  N h python3 "$WIRE" serve 22 53 8200 3>&- & N p python3 "$WIRE" serve 22 8006 3>&- & N s python3 "$WIRE" serve 443 2049 8443 8444 3>&- &
  N c python3 "$WIRE" serve 7000 3>&- &
  router_render
}
teardown_file() {
  local m
  pkill -f wire.py || true; pkill keepalived || true
  pkill -f cim-public-path || true
  for m in h r1 r2; do [[ ! -s "$W/$m/pid" ]] || kill -9 "$(cat "$W/$m/pid")" || true; done
}

# demo's web is a1's and acme's api is b1's; what is open, as a tenant may write it: rules that overlap
DEMO='{"addresses": {"web": {"to": "10.43.1.11", "open": [
  {"protocol": "tcp", "port": 8080, "from": ["0.0.0.0/0"]}, {"protocol": "udp", "port": 443, "from": ["0.0.0.0/0"]},
  {"protocol": "icmp", "from": ["172.31.3.0/24"]}]}}}'
ACME='{"addresses": {"api": {"to": "10.43.2.11", "open": [
  {"protocol": "tcp", "port": "8000-8100", "from": ["172.31.3.0/24"]}, {"protocol": "tcp", "port": 8080, "from": ["172.31.3.9", "172.31.1.161"]},
  {"protocol": "tcp", "port": 9000, "from": ["0.0.0.0/0"]}]}}}'

@test "the host, while its lab's network is nat still: cim's table beside libvirt's, the way out as it was; made once, verified" {
  libvirt_nat
  expect 172.31.1.102 p 172.31.3.9 7000
  run host_role --check
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ ! -e /etc/systemd/system/cim-public.service ]
  run host_role verify
  [ "$status" -ne 0 ]
  run host_role
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  # closed first: the table, forwarding, then the way in
  [ "$(cut -d' ' -f1,2 "$W/systemctl" | paste -sd,)" = "enable cim-public.service,restart cim-public.service,restart cim-public-path.service" ]
  expect 172.31.1.102 p 172.31.3.9 7000
  run host_role
  [[ "$status" -eq 0 && "$output" == *"changed=0"* ]] || { echo "$output"; false; }
  run host_role verify
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  # systemd reads the units, and names the bridge's device as they do
  run systemd-analyze verify /etc/systemd/system/cim-public.service /etc/systemd/system/cim-public-path.service
  ! grep 'cim-public' <<< "$output" | grep -v 'sys-subsystem\|not found' || { echo "$output"; false; }
  grep -qF "BindsTo=sys-subsystem-net-devices-card.device $(systemd-escape --path --suffix=device "/sys/subsystem/net/devices/$LABBR")" /etc/systemd/system/cim-public-path.service
  # and brings it back when the bridge is made again at once (seen on node2: WantedBy alone lost that start)
  grep -qF "UpheldBy=sys-subsystem-net-devices-card.device $(systemd-escape --path --suffix=device "/sys/subsystem/net/devices/$LABBR")" /etc/systemd/system/cim-public-path.service
}

@test "the lab's network goes from nat to open: no libvirt rules, the bridge another; the lab is never open to the LAN, and has its way out" {
  # the machines stop, the network goes: the table stays, by the interfaces' names
  bridge_away
  N h nft delete table ip libvirt_network
  N h nft list table ip cim_public >/dev/null
  bridge_back
  # before the path is there again: closed to the LAN, a way out, and what the host lacks is said
  expect nothing n 10.40.101.11 8006
  expect 172.31.1.102 p 172.31.3.9 7000
  run host_role verify
  [[ "$status" -ne 0 && "$(tr -s ' \n' ' ' <<< "$output")" == *"172.31.1.160/29 is not routed to 10.40.101.40"* ]] || { echo "$output"; false; }
  # the device's unit
  M h env PATH="$W/bin:$PATH" systemctl start cim-public-path.service
  run host_role verify
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "the host restarts: the table is loaded before there is a bridge, or a card; then the lab is up, closed, with its way out" {
  bridge_away
  N h nft flush ruleset
  M h env PATH="$W/bin:$PATH" systemctl start cim-public.service
  bridge_back
  expect nothing n 10.40.101.11 8006
  expect nothing c 10.40.101.20 2049
  expect 172.31.1.102 p 172.31.3.9 7000
  M h env PATH="$W/bin:$PATH" systemctl start cim-public-path.service
  host_role verify >/dev/null
  # without the table it would be open: what the test is about
  N h nft delete table ip cim_public
  expect 10.40.101.11 n 10.40.101.11 8006 && false || true
  expect 172.31.1.50 n 10.40.101.11 8006
  M h env PATH="$W/bin:$PATH" systemctl restart cim-public.service
  expect nothing n 10.40.101.11 8006
}

@test "the host's card goes down and comes up, then its bridge: it answers for the block again by itself" {
  # the kernel's part, with nobody watching: the addresses are gone, and stay gone
  card() { N h ip link set card down; N h ip link set card up; N h ip route replace default via 172.31.1.1; }
  M h env PATH="$W/bin:$PATH" systemctl stop cim-public-path.service
  M h /usr/local/libexec/cim-public-path on
  [ "$(N h ip neigh show proxy | wc -l)" -eq 8 ]
  card; sleep 2
  [ "$(N h ip neigh show proxy | wc -l)" -eq 0 ]
  run host_role verify
  [[ "$status" -ne 0 && "$output" == *"does not run"* ]]
  # and with it
  M h env PATH="$W/bin:$PATH" systemctl start cim-public-path.service
  local i
  for i in 1 2 3; do
    card; sleep 2
    N n arping -c 1 -w 2 -I eth0 172.31.1.160 && N n arping -c 1 -w 2 -I eth0 172.31.1.167
  done
  N h ip link set "$LABBR" down; N h ip link set "$LABBR" up; sleep 2
  N h ip route show 172.31.1.160/29 | grep -q 'via 10.40.101.40'
  run host_role verify
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -q '^put back: 172.31.1.160/29' "$W/units/cim-public-path.service.log"
  # taken away with the unit
  M h env PATH="$W/bin:$PATH" systemctl stop cim-public-path.service
  [ "$(N h ip neigh show proxy | wc -l)" -eq 0 ]
  M h env PATH="$W/bin:$PATH" systemctl start cim-public-path.service
}

@test "the timer: made once; before there is a router its run is in order; verified; its files systemd reads" {
  ROLE=public_sync run host_role verify
  [[ "$status" -ne 0 && "$output" == *"timer does not run"* ]] || { echo "$output"; false; }
  ROLE=public_sync run host_role --check
  [[ "$status" -eq 0 && "$output" != *"changed=0"* ]] || { echo "$output"; false; }
  [ ! -e /etc/systemd/system/cim-public-sync-lab.timer ]
  ROLE=public_sync run host_role
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  ROLE=public_sync run host_role
  [[ "$output" == *"changed=0"* ]] || { echo "$output"; false; }
  run systemd-analyze verify /etc/systemd/system/cim-public-sync-lab.service /etc/systemd/system/cim-public-sync-lab.timer
  ! grep 'cim-public-sync' <<< "$output" | grep -v 'not found\|not executable' || { echo "$output"; false; }
  tick
  cat "$W/units/cim-public-sync-lab.service.log"
  [ "$(cat "$W/units/cim-public-sync-lab.service.rc")" = 1 ]   # the routers are declared and off: it says so
  ROLE=public_sync run host_role verify
  [[ "$status" -ne 0 && "$output" == *"the last run of cim-public-sync-lab failed (1)"* ]] || { echo "$output"; false; }
}

@test "the routers, as made: nothing is let in; cim gives out two addresses and says what is open" {
  router_up r1; router_up r2
  wait_holder r1
  expect nothing c 172.31.1.161 8080
  expect 172.31.1.102 a1 172.31.3.9 7000 && false || true   # a tenant opens nothing to a private network
  run cim network address allocate demo web --address 172.31.1.161
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  run cim network address allocate acme api --address 172.31.1.162
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  run cim network address set demo <<< "$DEMO"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"router1"*"written"* && "$output" == *"router2"*"written"* ]]
  run cim network address set acme <<< "$ACME"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  run cim network address sync
  [[ "$output" == *"router1"*"unchanged"*"router2"*"unchanged"* ]] || { echo "$output"; false; }
  # the same on both, and rules that overlap are one set nft takes
  [ "$(M r1 nft list set inet filter public_open)" = "$(M r2 nft list set inet filter public_open)" ]
  M r1 nft list set inet filter public_open | grep -q '10.43.2.11 . tcp . 8000-8079 . 172.31.3.0/24'
}

@test "from outside: an open port answers, and sees the caller's own address; every other port, address and caller gets nothing" {
  local a
  expect 172.31.3.9 c 172.31.1.161 8080
  expect 172.31.1.50 n 172.31.1.161 8080
  expect 172.31.3.9 c 172.31.1.161 443 udp
  pings c 172.31.1.161
  ! pings n 172.31.1.161
  expect 172.31.3.9 c 172.31.1.162 8050
  expect 172.31.3.9 c 172.31.1.162 8080
  expect 172.31.3.9 c 172.31.1.162 9000
  expect nothing n 172.31.1.162 8050
  expect nothing c 172.31.1.161 443
  ! pings c 172.31.1.162
  # all of the eight: what is declared, nothing else, not a refusal
  # (.167 is the tenants' storage: 443 alone)
  for a in 160 163 164 165 166; do [ -z "$(N c python3 "$WIRE" scan "172.31.1.$a" 1 1100)" ]; done
  [ "$(N c python3 "$WIRE" scan 172.31.1.161 1 10000)" = 8080 ]
  [ "$(N c python3 "$WIRE" scan 172.31.1.167 1 10000)" = 443 ]
  # the open range's: where the VM listens on none, the refusal is the VM's
  [ "$(N c python3 "$WIRE" scan 172.31.1.162 1 10000)" = "$(seq -s ' ' 8000 8100) 9000" ]
  # nobody's is not the router's ssh, nor the host's
  expect nothing c 172.31.1.163 22
  # ARP: the host answers for the eight alone
  N n arping -c 1 -w 2 -I eth0 172.31.1.160 && N n arping -c 1 -w 2 -I eth0 172.31.1.167
  ! N n arping -c 1 -w 2 -I eth0 172.31.1.168
  ! N n arping -c 1 -w 2 -I eth0 10.40.101.11
}

@test "from outside, with a route by way of the host: no node, no NAS, no router, no VM's own address answers" {
  local x a p
  for x in n c; do
    for a in 10.40.101.11:22 10.40.101.11:8006 10.40.101.20:443 10.40.101.20:2049 10.40.101.40:22 10.40.101.41:22 10.40.101.42:22 10.43.1.11:8080 10.43.2.11:9000; do
      p="${a#*:}"; expect nothing "$x" "${a%:*}" "$p"
    done
  done
  # the site's host on its address in the lab: OpenBao, its ssh and DNS (rws-2ods)
  for x in n c; do for p in 22 53 8200; do expect nothing "$x" 10.40.101.1 "$p"; done; expect nothing "$x" 10.40.101.1 53 udp; done
  # without the rule they answer: what this is about
  N h nft insert rule ip cim_public input iifname card accept
  expect 172.31.1.50 n 10.40.101.1 8200
  N h nft delete rule ip cim_public input handle "$(N h nft -a list chain ip cim_public input | sed -n 's/.*iifname "card" accept # handle //p')"
  expect nothing n 10.40.101.1 8200
  # the site's host as before, on its own address; the lab's machines reach it, and each other
  expect 172.31.3.9 c 172.31.1.102 22
  expect 10.40.101.11 p 10.40.101.1 8200
  expect 10.40.101.11 p 10.40.101.20 2049
}

@test "inside: a public address of this site from a VM of it, its own too; a rule's network that has a public address has its VM" {
  expect 172.31.1.161 a1 172.31.1.161 8080
  expect 10.40.101.40 a2 172.31.1.161 8080
  expect 172.31.1.162 b1 172.31.1.161 8080
  expect 172.31.1.161 a1 172.31.1.162 8080
  expect nothing a2 172.31.1.162 8080
  expect 10.40.101.40 a2 172.31.1.162 9000
  expect nothing a1 172.31.1.162 8050
  # no way to another tenant's private address, nor to the site
  for x in 10.43.2.11:8080 10.40.101.11:8006 10.40.101.20:2049 10.40.101.1:8200 10.40.101.40:22 172.31.1.102:22 172.31.3.9:7000; do
    expect nothing a1 "${x%:*}" "${x#*:}"
  done
}

@test "out: a VM with a public address is seen as it, one without as the host; a VM that takes another's, or nobody's, gets nowhere" {
  local r a
  # 172.31.3.9 stands for the internet: not private, for this test
  for r in r1 r2; do M "$r" nft delete element inet filter private '{ 172.16.0.0/12 }'; done
  expect 172.31.1.161 a1 172.31.3.9 7000
  expect 172.31.1.102 a2 172.31.3.9 7000
  for a in 172.31.1.161 172.31.1.163 10.43.1.11; do
    N b1 ip addr add "$a/32" dev eth0
    expect nothing b1 172.31.3.9 7000 from "$a"
    # (the address it took is itself to it: that one it does not even send)
    [ "$a" = 172.31.1.161 ] || expect nothing b1 172.31.1.161 8080 from "$a"
    [ "$a" != 172.31.1.161 ] || expect 172.31.3.9 c 172.31.1.161 8080   # a1's still, while b1 has taken it
    N b1 ip addr del "$a/32" dev eth0
  done
  for r in r1 r2; do M "$r" nft add element inet filter private '{ 172.16.0.0/12 }'; done
}

@test "a container on a VM, its network's mtu larger than the tenant's: large replies hang without the router's mss, and pass with it" {
  # as <what> <who asks> <how> <address> [more]
  as() { local want=$1 got; got="$(N "$2" python3 "$WIRE" "$3" "$4" "${@:5}" 2>&1)"; [[ "$got" == "$want" ]] || { echo "${*:2} : $got, not $want"; return 1; }; }
  local r n=3000000
  container_up
  N k python3 "$WIRE" serve 8080 3>&- &
  # published on the VM's 8080, as docker run -p does: the way in by a1's public address
  N a1 nft -f - <<< 'table ip docker { chain prerouting { type nat hook prerouting priority dstnat; iifname "eth0" tcp dport 8080 dnat to 172.17.0.2; }; }'
  # 172.31.3.9 stands for the internet, as above
  for r in r1 r2; do M "$r" nft delete element inet filter private '{ 172.16.0.0/12 }'; M "$r" nft flush chain inet filter mss; done
  # without the rule: a small answer comes, and the VM itself is fine; the container's large ones hang
  expect 172.31.1.161 k 172.31.3.9 7000
  as all a1 pull 172.31.3.9 7000 "$n"
  as "1460 1460" k mss 172.31.3.9 7000
  as stuck k pull 172.31.3.9 7000 "$n"
  as stuck k push 172.31.3.9 7000 "$n"
  as stuck c push 172.31.1.161 8080 "$n"
  as stuck c pull 172.31.1.161 8080 "$n"
  [[ "$(lost c)" -gt 0 && "$(lost k)" -gt 0 ]]   # it was said, and not heard
  # with it, as the router was made
  for r in r1 r2; do M "$r" nft -f /etc/nftables.conf; M "$r" nft delete element inet filter private '{ 172.16.0.0/12 }'; done
  for r in c k; do N "$r" nft reset counters >/dev/null; N "$r" nft flush chain ip lost input; N "$r" nft add rule ip lost input icmp type destination-unreachable icmp code frag-needed counter drop; done
  as all k pull 172.31.3.9 7000 "$n"
  as all k push 172.31.3.9 7000 "$n"
  as all c push 172.31.1.161 8080 "$n"
  as all c pull 172.31.1.161 8080 "$n"
  as all k pull 172.31.1.162 9000 "$n"
  as all k push 172.31.1.162 9000 "$n"
  [[ "$(lost c)" == 0 && "$(lost k)" == 0 ]]     # nothing was too large
  # the leg's size both ways; between two legs the smaller; b1, which does not know its own, has it too
  as "1410 1410" k mss 172.31.3.9 7000
  as "1410 1410" c mss 172.31.1.161 8080
  as "1360 1360" k mss 172.31.1.162 9000
  as "1360 1360" b1 mss 172.31.3.9 7000
  # one that is smaller stays, whoever says it
  as "1000 1000" k mss 172.31.3.9 7000 1000
  as "1000 1000" c mss 172.31.1.161 8080 1000
  for r in r1 r2; do M "$r" nft add element inet filter private '{ 172.16.0.0/12 }'; done
  N a1 nft delete table ip docker
}

@test "the tenants' storage: https from outside, from the site and from each tenant, asked by the routers; no other port of its address, nothing else of the NAS" {
  local who x
  for who in c n h a1 b1; do expect 10.40.101.40 "$who" 172.31.1.167 443; done
  for who in c n a1 b1; do
    for x in 22 2049 8443 8444; do expect nothing "$who" 172.31.1.167 "$x"; done
    for x in 443 2049 8443 8444; do expect nothing "$who" 10.40.101.20 "$x"; done
    if pings "$who" 172.31.1.167; then false; fi
  done
  # a VM with a public address of its own is not seen by it there
  expect 10.40.101.40 a1 172.31.1.167 443
  # nobody's to have
  run cim network address allocate demo mine --address 172.31.1.167
  [[ "$status" -ne 0 && "$output" == *"not in the site's"* ]] || { echo "$output"; false; }
  run cim network address list
  [[ "$output" == *$'172.31.1.167\tsite\tstatic'* ]] || { echo "$output"; false; }
}

@test "a VM that forges the other router's announcements moves nothing" {
  N a1 python3 "$WIRE" vrrp 10.43.1.2 10.40.101.42 40
  [ "$(holder)" = r1 ]
  N a1 python3 "$WIRE" vrrp 10.40.101.41 10.40.101.42 40
  [ "$(holder)" = r1 ]
  expect 172.31.3.9 c 172.31.1.161 8080
}

@test "a port closed ends its connections, and no others; an address moved goes to the other VM, both ways" {
  N c python3 "$WIRE" flow talk 172.31.1.161 8080 20 > "$W/f1" 3>&- & N c python3 "$WIRE" flow talk 172.31.1.162 8080 20 > "$W/f2" 3>&- &
  sleep 2
  run cim network address set demo <<< '{"addresses": {"web": {"to": "10.43.1.11", "open": [{"protocol": "tcp", "port": 443, "from": ["0.0.0.0/0"]}]}}}'
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  # both connections outlast the command, whatever it took
  [ ! -s "$W/f1" ] && [ ! -s "$W/f2" ]
  for x in {1..100}; do [[ ! -s "$W/f1" || ! -s "$W/f2" ]] || break; sleep 0.25; done
  [[ "$(cat "$W/f1")" == dead* && "$(cat "$W/f2")" == alive* ]] || { cat "$W/f1" "$W/f2"; false; }
  expect nothing c 172.31.1.161 8080
  expect 172.31.3.9 c 172.31.1.161 443
  # to a2, which alone listens on 7001
  N a2 python3 "$WIRE" serve 7001 3>&- &
  run cim network address set demo <<< '{"addresses": {"web": {"to": "10.43.1.12", "open": [{"protocol": "tcp", "port": 7001, "from": ["0.0.0.0/0"]}]}}}'
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  expect 172.31.3.9 c 172.31.1.161 7001
  # a new VM with the removed one's address has none of its open ports
  run cim network address set demo <<< '{"addresses": {}}'
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  expect nothing c 172.31.1.161 7001
  run cim network address set demo <<< "$DEMO"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "a VM's dynamic address for a static one: one step, never both nor neither; what is open through the old ends, sent or asked" {
  local x new r
  # there, back, and there again
  run cim network address allocate demo dyn --pool dynamic --address 172.31.1.163
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  run cim network address allocate demo eip
  [[ "$status" -eq 0 && "$output" == *172.31.1.164* ]] || { echo "$output"; false; }
  give() { cim network address set demo <<< '{"addresses": {"'"$1"'": {"to": "10.43.1.12", "open": [
    {"protocol": "udp", "port": 443, "from": ["0.0.0.0/0"]}, {"protocol": "tcp", "port": 8080, "from": ["0.0.0.0/0"]}]}}}'; }
  give dyn
  for new in eip dyn eip; do
    local from=172.31.1.163 to=172.31.1.164
    [ "$new" = eip ] || { from=172.31.1.164; to=172.31.1.163; }
    N c python3 "$WIRE" watch 443 14 "$from" "$to" > "$W/watch" 3>&- &
    x=$!
    N c python3 "$WIRE" flow stream "$from" 8080 14 > "$W/f1" 3>&- & N c python3 "$WIRE" flow talk "$from" 8080 14 > "$W/f2" 3>&- &
    sleep 2
    give "$new"
    # at once, on what was open too
    expect nothing c "$from" 8080
    expect 172.31.3.9 c "$to" 8080
    ! N r1 conntrack -L --orig-dst "$from" 2>/dev/null | grep -q ESTABLISHED
    wait "$x"; sleep 3
    [[ "$(cat "$W/f1")" == dead* && "$(cat "$W/f2")" == dead* ]] || { cat "$W/f1" "$W/f2"; false; }
    # the old, then the new; between them at most the one round that the change fell into
    mapfile -t r < "$W/watch"
    [[ "${r[0]}" == "$from "* && "${r[-1]}" == "$to "* ]] || { cat "$W/watch"; false; }
    case "${#r[@]}" in 2) ;; 3) [[ "${r[1]}" == *" 1" ]] || { cat "$W/watch"; false; } ;; *) cat "$W/watch"; false ;; esac
  done
  # and out: the VM is seen as the one it has
  for x in r1 r2; do M "$x" nft delete element inet filter private '{ 172.16.0.0/12 }'; done
  expect 172.31.1.164 a2 172.31.3.9 7000
  for x in r1 r2; do M "$x" nft add element inet filter private '{ 172.16.0.0/12 }'; done
  run cim network address release demo dyn
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  cim network address set demo <<< "$DEMO"
}

@test "a connection through an address that is not the VM's any more ends by the rules alone, before its entry is taken out" {
  # what the table does by itself: loaded as the member's script does, and nothing after it
  cim network address set demo <<< '{"addresses": {"eip": {"to": "10.43.1.12", "open": [{"protocol": "tcp", "port": 8080, "from": ["0.0.0.0/0"]}]}}}'
  N c python3 "$WIRE" flow stream 172.31.1.164 8080 8 > "$W/f1" 3>&- &
  sleep 2
  M r1 bash -c 'sed -e "s/172.31.1.164/172.31.1.165/g" /etc/cim/public.nft > /run/moved.nft; nft -f /run/moved.nft'
  N r1 conntrack -L --orig-dst 172.31.1.164 2>/dev/null | grep -q ESTABLISHED   # it is there still
  sleep 9
  [[ "$(cat "$W/f1")" == dead* ]] || { cat "$W/f1"; false; }
  cim network address set demo <<< "$DEMO"
  cim network address release demo eip
}

@test "a table that is wrong, or cut short, changes nothing; nftables loaded again has the addresses" {
  local before s="$PKG/home/.local/lib/anfs/tools/cim/sh/public-member.sh"
  rules() { M r1 nft list ruleset | sed 's/counter packets [0-9]* bytes [0-9]*//' | tr -s ' \t,' '\n' | LC_ALL=C sort; }   # a hashed map lists in any order
  before="$(rules)"
  run M r1 bash "$s" < <(sed 's/ : 10.43.1.11/ : nonsense.invalid/' "$W/r1/cim/public.nft")
  [ "$status" -ne 0 ]
  run M r1 bash "$s" < <(sed '$d' "$W/r1/cim/public.nft")
  [[ "$status" -ne 0 && "$output" == *"cut short"* ]]
  run M r1 bash "$s" < /dev/null
  [ "$status" -ne 0 ]
  [ "$(rules)" = "$before" ] || { diff <(rules) <(echo "$before"); false; }
  M r1 nft -f /etc/nftables.conf
  [ "$(rules)" = "$before" ] || { diff <(rules) <(echo "$before"); false; }
  expect 172.31.3.9 c 172.31.1.161 8080
}

@test "a router is lost: the other goes on, open connections too; back with its old disk, it does not take over until cim has given it today's" {
  N c python3 "$WIRE" flow talk 172.31.1.161 8080 14 > "$W/f1" 3>&- &
  sleep 2
  router_down r1
  wait_holder r2
  expect 10.40.101.40 c 172.31.1.167 443   # the storage too
  sleep 13
  [[ "$(cat "$W/f1")" == alive* ]] || { cat "$W/f1"; false; }
  # while it is away a port is closed: the one that is there has it, and the command says who has not
  run cim network address set acme <<< '{"addresses": {}}'
  [ "$status" -ne 0 ]
  [[ "$output" == *"router1"*"does not answer on ssh"* && "$output" == *"router2"*"written"* && "$output" == *"cim network address sync"* ]] || { echo "$output"; false; }
  router_up r1
  sleep 6
  M r1 nft list map ip nat public_in | grep -q 10.43.2.11   # what its disk says is old
  [ "$(holder)" = r2 ]
  expect nothing c 172.31.1.162 9000
  expect 172.31.3.9 c 172.31.1.161 8080
  run cim network address sync
  [[ "$status" -eq 0 && "$output" == *"router1"*"written"*"router2"*"unchanged"* ]] || { echo "$output"; false; }
  wait_holder r1
  expect nothing c 172.31.1.162 9000
  expect 172.31.3.9 c 172.31.1.161 8080
}

@test "a router back from a restart with a table that is old: the timer gives it today's, and it takes over by itself" {
  router_down r1; wait_holder r2
  run cim network address set demo <<< '{"addresses": {"web": {"to": "10.43.1.11", "open": [{"protocol": "udp", "port": 443, "from": ["0.0.0.0/0"]}]}}}'
  [ "$status" -ne 0 ]
  router_up r1; sleep 4
  [ "$(holder)" = r2 ]
  M r1 nft list set inet filter public_open | grep -q 'tcp . 8080'   # the old one
  tick
  [ "$(cat "$W/units/cim-public-sync-lab.service.rc")" = 0 ] || { cat "$W/units/cim-public-sync-lab.service.log"; false; }
  [ ! -s "$W/units/cim-public-sync-lab.service.log" ]   # quiet when it went well
  ! pgrep -f 'ssh-agent -a /run/cim-public-sync' >/dev/null
  wait_holder r1
  ! M r1 nft list set inet filter public_open | grep -q 'tcp . 8080'
  ROLE=public_sync run host_role verify
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "the timer and a change at once: whoever is last, the routers have what was asked last" {
  local i to stop="$W/stop"
  : > "$W/ticks"
  (while [[ ! -e "$stop" ]]; do tick; echo x >> "$W/ticks"; done) 3>&- &
  for i in 1 2 3 4 5 6; do
    to=10.43.1.1$((i % 2 + 1))
    run cim network address set demo <<< '{"addresses": {"web": {"to": "'"$to"'", "open": [{"protocol": "tcp", "port": 8080, "from": ["0.0.0.0/0"]}]}}}'
    [ "$status" -eq 0 ] || { : > "$stop"; echo "$output"; false; }
    [[ "$(M r1 nft list map ip nat public_in)$(M r2 nft list map ip nat public_in)" != *"172.31.1.161 : 10.43.1.1$(((i + 1) % 2 + 1))"* ]] || { : > "$stop"; false; }
  done
  : > "$stop"; wait
  [ "$(wc -l < "$W/ticks")" -ge 2 ]
  M r1 nft list map ip nat public_in | grep -q '172.31.1.161 : 10.43.1.11'
  M r2 nft list map ip nat public_in | grep -q '172.31.1.161 : 10.43.1.11'
  cim network address set demo <<< "$DEMO"
}

@test "network test's public path: all in order; then each thing that is not, by name; the timer's run mends the routers" {
  check() { run cimlib 'cim_public_verify'; }
  check
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" != *FAIL* && "$output" == *"router1: its rules have today's table"* && "$output" == *"router2: today's table is on its disk"* \
    && "$output" == *"cim-public-sync-lab.timer runs"* && "$output" == *"h: answers for every address"* && "$output" == *"for no VM, is silent"* \
    && "$output" == *"172.31.1.161 answers on 8080, as opened: the way in works"* ]] || { echo "$output"; false; }
  M r1 bash -c ': > /etc/cim/public.nft; mv /run/cim/public /run/cim/x'
  M r2 nft add element inet filter public_open '{ 10.43.1.12 . tcp . 22 . 0.0.0.0/0 }'
  M r2 nft delete element ip nat public_in '{ 172.31.1.161 }'
  N h ip neigh del proxy 172.31.1.165 dev card
  echo inactive > "$W/units/cim-public-sync-lab.timer"
  check
  [ "$status" -ne 0 ]
  local w
  for w in "router1: not given its public addresses since it started" "router1: the table on its disk is not today's" \
      "10.43.1.12 . tcp . 22 . 0.0.0.0/0 is not cim's" "172.31.1.161 : 10.43.1.11 is missing" \
      "cim-public-sync-lab.timer does not run here" "h: does not answer for 172.31.1.165"; do
    [[ "$output" == *"$w"* ]] || { echo "not said: $w"; echo "$output"; false; }
  done
  tick
  echo active > "$W/units/cim-public-sync-lab.timer"; N h ip neigh add proxy 172.31.1.165 dev card
  check
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  CUT=r2 check
  [[ "$status" -ne 0 && "$output" == *"router2: it does not answer on ssh"* ]] || { echo "$output"; false; }
}

@test "both restarted: the first serves from its disk, so the site comes back by itself" {
  router_down r1; router_down r2
  router_up r2; router_up r1
  wait_holder r1
  [ ! -e "$W/r1/cim/none" ] && ! M r1 test -e /run/cim/public
  expect 172.31.3.9 c 172.31.1.161 8080
  cim network address sync
  [ "$(holder)" = r1 ]
}

@test "an address given back is closed on both before it is anybody's; a router that does not answer keeps it its owner's" {
  CUT=r2 run cim network address release demo web
  [ "$status" -ne 0 ]
  run cim network address list --owner=demo
  [[ "$output" == *$'172.31.1.161\theld\tdynamic\tdemo\tweb'* ]] || { echo "$output"; false; }
  expect nothing c 172.31.1.161 8080
  run cim network address release demo web
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  run cim network address list
  [[ "$output" == *$'172.31.1.161\tfree'* ]] || { echo "$output"; false; }
}

@test "a site that takes its public block out: the timer goes with it" {
  ROLE=public_sync run host_role -e public_block=
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ ! -e /etc/systemd/system/cim-public-sync-lab.timer ] && [ ! -e /etc/systemd/system/cim-public-sync-lab.service ]
  grep -q '^disable --now cim-public-sync-lab.timer' "$W/systemctl"
  ROLE=public_sync run host_role -e public_block=
  [[ "$output" == *"changed=0"* ]] || { echo "$output"; false; }
}
