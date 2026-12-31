# cim: the site's public addresses (rws-xno2): addresses of the site's public block, each a tenant's,
# each translated one to one by the site's router to a VM of theirs, closed until a port is opened. The
# site declares the block in inventory/group_vars/all.yml:
#
#   public_block: 172.31.1.160/29   eight addresses, all of which can be used
#   public_pools: {dynamic: 172.31.1.160/30, static: 172.31.1.164/30}
#                                   optional: the block in two, all of it. Which pool an address is of is
#                                   cim's alone: the routers and the host do not know, so a change of it
#                                   is no plan's
#   public_host: node2              a nested lab's host, which passes the block in (the public_host role
#                                   of the hosts layer); left out, the router is on the LAN and answers
#
# The router's rules for them are fixed (kinds/router: its members are made anew once, when the block is
# first declared) and look in sets. Which address is whose, which VM it goes to and what is open on it is
# kept here, in $SITE_STATE/public.json (public.py), and the whole of it is given to every member over
# ssh, as the automation account (public-member.sh): no new VM, no restart. Sourced by cim.sh; functions
# only.

# The site's public block, "" when it declares none
# shellcheck disable=SC2034 # its globals are the library's and the commands' (cim.sh)
cim_public_block() { cim_yq .public_block "$SITE_INV/group_vars/all.yml"; }

# Whether the site declares anything of it: a site that does not has nothing of this file's
cim_public_declared() {
  [[ -n "$(cim_yq '.public_block // .public_host // (.public_pools | keys | .[0])' "$SITE_INV/group_vars/all.yml")" ]]
}

# The entry of network.yml that serves the block: the first of kind router, "" when none
cim_public_entry() {
  local name
  while IFS= read -r name; do
    [[ "$(cim_entry_kind network "$name")" != router ]] || { printf '%s\n' "$name"; return 0; }
  done < <(cim_entry_names network)
}

# What public.py works from, as JSON: what the site declares
cim_public_request() {
  local net="$SITE_NETWORK" hosts="$SITE_INV/hosts.yml"
  [[ -f "$net" ]] || net=/dev/null
  [[ -f "$hosts" ]] || hosts=/dev/null
  SITE="$SITE_NAME" NET="$net" HOSTS="$hosts" yq -o=json -I=0 '
    ([load(strenv(NET)) | select(tag == "!!map") | to_entries | .[] | select(.value.kind == "router")]) as $r | {
      "site": strenv(SITE), "block": (.public_block // ""), "host": (.public_host // ""), "pools": (.public_pools // {}),
      "lan": .lan_cidr, "storage": (.storage_cidr // ""), "supernet": (.tenant_supernet // ""),
      "routing": (.ip_blocks.routing // []), "exposed": (.ip_blocks.exposed // []),
      "hosts": ((load(strenv(HOSTS)).all.hosts // {}) | map_values(.os // "")),
      "routers": ($r | map(.key)), "entry": ($r[0].value // {})
    }' "$SITE_INV/group_vars/all.yml"
}

# public.py <command> [argument...], with the site's request and state. Its refusal (65) is a line on
# stderr
cim_public_py() {
  local req
  req="$(cim_public_request)" || return 1
  REQUEST="$req" STATE="$SITE_STATE/public.json" US="$ANFS_US" python3 -B "$ANFS_CIM_LIB_HOME/sh/public.py" "$@"
}

# What is wrong with public_block and public_host, into REPLY ("" when nothing, or none declared)
cim_public_problem() {
  REPLY=""
  cim_public_declared || return 0
  REPLY="$(cim_public_py check 2>&1)" || [[ -n "$REPLY" ]] || REPLY="public_block: it does not read"
}

# The site's facts of a network entry (stdin, {"site": ...}), with the block when it is declared, and
# byte for byte as they were when it is not: the entry's fingerprint is made of them
cim_public_site_vars() {
  local block
  block="$(cim_public_block)"
  [[ -n "$block" ]] || { cat; return 0; }
  BLOCK="$block" HOST_="$(cim_yq .public_host "$SITE_INV/group_vars/all.yml")" yq -p=json -o=json -I=2 \
    '.site.public = {"cidr": strenv(BLOCK), "host": strenv(HOST_)}'
}

# Whether <layer>'s <name> is the entry that serves the site's public block
cim_public_serves() {
  [[ "$1" == network && -n "$(cim_public_block)" && "$(cim_public_entry)" == "$2" ]]
}

# The members of the entry that serves the block, as its last apply made them: "<name> <address>" each
cim_public_members() {
  cim_lan_hosts | E="network/$(cim_public_entry)" awk '$4 == ENVIRON["E"] { print $1, $2 }'
}

# A command on a member, as root. Usage: cim_public_on <address> <script> [argument...]
cim_public_on() {
  local ip="$1" user cmd
  user="$(cim_yq .automation_user "$SITE_INV/group_vars/all.yml")"
  printf -v cmd '%q ' bash -c "$2" cim-public "${@:3}"
  # shellcheck disable=SC2086 # _CIM_SSH_OPTS is words
  ssh $_CIM_SSH_OPTS "${user:-ansible}@$ip" "sudo -n ${cmd% }"
}

# Why a command on a member failed, into REPLY. Usage: cim_public_why <its exit> <its output>
cim_public_why() {
  case "$1" in
    3) REPLY="its rules have no sets for public addresses yet (cim network apply $(cim_public_entry))" ;;
    255) REPLY="it does not answer on ssh: ${2##*$'\n'}" ;;
    *) REPLY="${2##*$'\n'}" ;;
  esac
}

# Until a member just made has its sets, <times> 2 s apart. False with why in REPLY
cim_public_wait() {
  local rc=0 out
  # shellcheck disable=SC2016 # the member's
  out="$(cim_public_on "$1" 'for ((i = 1; ; i++)); do ! nft list set inet filter public_open >/dev/null 2>&1 || exit 0; ((i < $1)) || exit 3; sleep 2; done' "$2" </dev/null 2>&1)" || rc=$?
  (( rc == 0 )) || { cim_public_why "$rc" "$out"; return 1; }
}

# Give a member the table (stdin). SAID: written, unchanged; else false with why in REPLY.
# Usage: cim_public_write <address> <how many times to look for its sets>
cim_public_write() {
  local rc=0 out
  SAID="" REPLY=""
  out="$(cim_public_on "$1" "$(cat "$ANFS_CIM_LIB_HOME/sh/public-member.sh")" "$2" 2>&1)" || rc=$?
  (( rc == 0 )) || { cim_public_why "$rc" "$out"; return 1; }
  SAID="${out##*$'\n'}"
}

# One writer at a time, each with the table as it is once it is its turn: else the timer's could be made
# before a change and arrive after it. Waits, as a run is short: a router that does not answer takes
# 10 s. The site's agent is started first: started by a holder it would keep the lock for its life. A
# command that changes what cim keeps takes it before, so its 75 has changed nothing.
cim_public_lock() {
  [[ -z "${_CIM_PUBLIC_LOCK:-}" ]] || return 0
  cim_agent_start
  mkdir -p "$SITE_STATE"
  exec {_CIM_PUBLIC_LOCK}> "$SITE_STATE/public.lock"
  flock -w "${_CIM_PUBLIC_LOCK_WAIT:-90}" "$_CIM_PUBLIC_LOCK" \
    || anfs_fail 75 "another cim is giving the routers their public addresses still ($(anfs_display "$SITE_STATE/public.lock")): run this again"
}
cim_public_unlock() { exec {_CIM_PUBLIC_LOCK}>&-; _CIM_PUBLIC_LOCK=""; }

# The table to every member, an item each. False when one did not take it: what it has is as it was
cim_public_write_all() {
  local m ip table rc=0
  local -a members=()
  cim_public_lock
  table="$(cim_public_py table)" || { cim_public_unlock; return 1; }
  mapfile -t members < <(cim_public_members)
  for m in "${members[@]}"; do
    read -r m ip <<< "$m"
    if cim_public_write "$ip" 1 <<< "$table"; then anfs_item "$m" "$SAID" "at $ip"
    else anfs_item "$m" failed "$REPLY"; rc=1
    fi
  done
  cim_public_unlock
  return "$rc"
}

# A member just made (its VM is new, its sets empty, its ssh host key another): the table, before the
# next one is touched, so that one of the two always has it. False with why in REPLY
cim_public_member_made() {
  local m="$1" ip="$2" table tries=90 rc=0
  (( _CIM_WAIT > 0 )) || tries=1
  ssh-keygen -R "$ip" -f "$CIM_AGENT_DIR/known_hosts" >/dev/null 2>&1 || true
  # its first boot may take minutes: not while the others wait for their turn
  cim_public_wait "$ip" "$tries" || return 1
  cim_public_lock
  if table="$(cim_public_py table)"; then cim_public_write "$ip" 1 <<< "$table" || rc=1
  else REPLY="the public addresses' table could not be made" rc=1
  fi
  cim_public_unlock
  (( rc == 0 )) || return 1
  anfs_item "$m" "$SAID" "the site's public addresses"
}

# For a plan that makes the members anew because the block is new to them: why, once.
# Usage: cim_public_plan_note <layer> <name> (after cim_entry_render), into PLAN_NOTES
cim_public_plan_note() {
  local had
  cim_public_serves "$1" "$2" || return 0
  cim_record_get "$1" "$2" applied
  [[ -n "$REPLY" ]] || return 0
  had="$(cim_tofu_outputs | yq -p=json -oy -r '[(.files // {})[]["/etc/nftables.conf"] | select(contains("public_open"))] | length' 2>/dev/null)" || had=0
  [[ "${had:-0}" == 0 ]] || return 0
  PLAN_NOTES+=("$(cim_entry_label "$1" "$2"): the site's public block ($(cim_public_block)) is new to its rules, so its members are made anew, this once, the backup first; giving an address or opening a port never does it (cim network address)")
}

# As the block's, for a router with legs made before cim 0.20.1: its rules do not lower TCP's mss
# (kinds/router, rws-g6rj), so its members are made anew once.
# Usage: cim_router_plan_note <layer> <name> (after cim_entry_render), into PLAN_NOTES
cim_router_plan_note() {
  local old
  [[ "$1" == network && "$(cim_entry_kind "$1" "$2")" == router ]] || return 0
  cim_record_get "$1" "$2" applied
  [[ -n "$REPLY" ]] || return 0
  old="$(cim_tofu_outputs | yq -p=json -oy -r '[(.files // {})[]["/etc/nftables.conf"] | select(contains("\"leg1\"") and (contains("maxseg") | not))] | length' 2>/dev/null)" || old=0
  [[ "${old:-0}" != 0 ]] || return 0
  PLAN_NOTES+=("$(cim_entry_label "$1" "$2"): new in cim's rules for a router: TCP's segments are kept to each tenant network's mtu (large replies to a container on a VM hung), so its members are made anew, this once, the backup first")
}

# --- The checks (cim network test, of the entry that serves the block) ----------------------------

cim_public_ok() { printf 'ok    %s\n' "$*"; }
cim_public_bad() { printf 'FAIL  %s\n' "$*"; _CIM_PUBLIC_FAILS=$((_CIM_PUBLIC_FAILS + 1)); }

# Whether a TCP connection to <address> <port> from this machine gets an answer, a refusal too
cim_public_answers() {
  local said
  # shellcheck disable=SC2016 # its own arguments
  said="$(LC_ALL=C timeout 3 bash -c 'exec 3<> "/dev/tcp/$1/$2"' x "$1" "$2" 2>&1)" || [[ "$said" == *"Connection refused"* ]]
}

# The public path, read-only, an "ok" or "FAIL" line each: every member has today's table, in its rules
# and on its disk, and the mark; the timer runs; the site's host passes the block in; from here, an
# address that is for no VM is silent, and one that is open answers. False when one failed
cim_public_verify() {
  local m ip out table a to port host via timer rc
  local -a members=()
  _CIM_PUBLIC_FAILS=0
  cim_public_lock
  table="$(cim_public_py table)" || { cim_public_unlock; cim_public_bad "the public addresses' table could not be made"; return 1; }
  mapfile -t members < <(cim_public_members)
  (( ${#members[@]} > 0 )) || cim_public_bad "no router is made (cim network apply $(cim_public_entry))"
  for m in "${members[@]}"; do
    read -r m ip <<< "$m"
    rc=0
    out="$(cim_public_on "$ip" '[[ -e /run/cim/public ]] && echo "mark yes" || echo "mark no"
      cmp -s - /etc/cim/public.nft && echo "disk yes" || echo "disk no"
      for x in "map ip nat public_in" "map ip nat public_out" "set inet filter public_pair" "set inet filter public_open" "set inet filter public_ping"; do nft list $x || exit 3; done' \
      <<< "$table" 2>/dev/null)" || rc=$?
    case "$rc" in
      0) ;;
      3) cim_public_bad "$m: its rules have no sets for public addresses (cim network apply $(cim_public_entry))"; continue ;;
      *) cim_public_bad "$m: it does not answer on ssh at $ip"; continue ;;
    esac
    if [[ "$out" == *"mark yes"* ]]; then cim_public_ok "$m: given its public addresses since it started"
    else cim_public_bad "$m: not given its public addresses since it started, so it leaves the traffic to its peer (cim network address sync)"
    fi
    if [[ "$out" == *"disk yes"* ]]; then cim_public_ok "$m: today's table is on its disk"
    else cim_public_bad "$m: the table on its disk is not today's (cim network address sync)"
    fi
    if REPLY="$(TABLE="$table" cim_public_py compare <<< "$out" 2>&1)"; then cim_public_ok "$m: its rules have today's table"
    else cim_public_bad "$m: its rules do not have today's table: ${REPLY//$'\n'/; } (cim network address sync)"
    fi
  done
  cim_public_unlock
  if cim_site_has_backplane; then
    timer="cim-public-sync-$SITE_NAME.timer"
    if [[ "$(systemctl is-active "$timer" 2>/dev/null)" == active ]]; then cim_public_ok "$timer runs: a router that restarts is given its addresses"
    else cim_public_bad "$timer does not run here: a router that restarts is not given its addresses (cim host apply, of the backplane)"
    fi
  fi
  # the way in, when it is this machine that passes it (else: cim host test of public_host)
  host="$(cim_yq .public_host "$SITE_INV/group_vars/all.yml")"
  if [[ -n "$host" ]] && cim_hosts_backplane "$host"; then
    via="$(cim_public_py vip)"
    if [[ "$(ip -4 route show "$(cim_public_block)" 2>/dev/null)" == *"via $via "* ]]; then cim_public_ok "$host: routes the public block to $via"
    else cim_public_bad "$host: does not route the public block to $via (cim host apply $host)"
    fi
    out="$(comm -23 <(cim_public_py block | LC_ALL=C sort) <(ip -4 neigh show proxy 2>/dev/null | awk '{ print $1 }' | LC_ALL=C sort) | paste -sd' ')"
    if [[ -z "$out" ]]; then cim_public_ok "$host: answers for every address of the block"
    else cim_public_bad "$host: does not answer for $out (cim host apply $host)"
    fi
  fi
  # shellcheck disable=SC2034 # port: a word a line
  while read -r a to port; do
    case "$to" in
      silent)
        if cim_public_answers "$a" 22; then cim_public_bad "$a is for no VM, and something answers on it (ssh, 22)"
        else cim_public_ok "$a, for no VM, is silent"
        fi ;;
      # a VM may be off, so this alone fails nothing
      *)
        if cim_public_answers "$a" "$port"; then cim_public_ok "$a answers on $port, as opened: the way in works"
        else printf 'note  %s\n' "$a does not answer on $port, which is open: is the VM $to on?"
        fi ;;
    esac
  done < <(cim_public_py probes)
  (( _CIM_PUBLIC_FAILS == 0 ))
}
