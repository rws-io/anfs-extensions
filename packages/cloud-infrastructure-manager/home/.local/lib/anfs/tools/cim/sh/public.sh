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

# Give a member the table (stdin). SAID: written, unchanged; else false with why in REPLY.
# Usage: cim_public_write <address> <how many times to look for its sets>
cim_public_write() {
  local ip="$1" user rc=0 out cmd
  user="$(cim_yq .automation_user "$SITE_INV/group_vars/all.yml")"
  printf -v cmd 'sudo -n bash -c %q cim-public %q' "$(cat "$ANFS_CIM_LIB_HOME/sh/public-member.sh")" "$2"
  SAID="" REPLY=""
  # shellcheck disable=SC2086 # _CIM_SSH_OPTS is words
  out="$(ssh $_CIM_SSH_OPTS "${user:-ansible}@$ip" "$cmd" 2>&1)" || rc=$?
  case "$rc" in
    0) SAID="${out##*$'\n'}" ;;
    3) REPLY="its rules have no sets for public addresses yet (cim network apply $(cim_public_entry))"; return 1 ;;
    255) REPLY="it does not answer on ssh: ${out##*$'\n'}"; return 1 ;;
    *) REPLY="${out##*$'\n'}"; return 1 ;;
  esac
}

# The table to every member, an item each. False when one did not take it: what it has is as it was
cim_public_write_all() {
  local m ip table rc=0
  local -a members=()
  table="$(cim_public_py table)" || return 1
  mapfile -t members < <(cim_public_members)
  cim_agent_start
  for m in "${members[@]}"; do
    read -r m ip <<< "$m"
    if cim_public_write "$ip" 1 <<< "$table"; then anfs_item "$m" "$SAID" "at $ip"
    else anfs_item "$m" failed "$REPLY"; rc=1
    fi
  done
  return "$rc"
}

# A member just made (its VM is new, its sets empty, its ssh host key another): the table, before the
# next one is touched, so that one of the two always has it. False with why in REPLY
cim_public_member_made() {
  local m="$1" ip="$2" table tries=90
  (( _CIM_WAIT > 0 )) || tries=1
  ssh-keygen -R "$ip" -f "$CIM_AGENT_DIR/known_hosts" >/dev/null 2>&1 || true
  table="$(cim_public_py table)" || { REPLY="the public addresses' table could not be made"; return 1; }
  cim_public_write "$ip" "$tries" <<< "$table" || return 1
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
