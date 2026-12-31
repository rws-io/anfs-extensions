# cim network address: the site's public addresses, given out and pointed at VMs (sh/public.sh).
# Sourced by bin/cim only (not cim.sh); functions only.

# Every one of these: the site, with a public block that is right, and a router to serve it
cim_address_ready() {
  cim_require_yq
  cim_site
  [[ -n "$(cim_public_block)" ]] \
    || anfs_die "$SITE_NAME has no public addresses: it declares no public_block ($(anfs_display "$SITE_INV/group_vars/all.yml"))"
  cim_public_problem
  [[ -z "$REPLY" ]] || anfs_die_next "$(cim_validate_site_cmd)" "$REPLY"
  [[ -n "$(cim_public_entry)" ]] || anfs_die "$SITE_NAME has a public block and no router to serve it: an entry of kind router in $(anfs_display "$SITE_NETWORK")"
}

# public.py, its refusal ending the command (65). Usage: cim_address_py <command> [argument...]; REPLY
cim_address_py() {
  local rc=0
  REPLY="$(cim_public_py "$@" 2>&1)" || rc=$?
  (( rc == 0 )) || anfs_fail "$(( rc == 65 ? 65 : 1 ))" "${REPLY##*$'\n'}"
}

# The routers are there to be given it, before anything is kept
cim_address_routers() {
  [[ -n "$(cim_public_members)" ]] || anfs_fail 75 "the router is not made yet: cim network apply $(cim_public_entry)"
}

# To every member, or the command failed: what is kept is what is wanted, and sync gives it again
cim_address_write() {
  cim_public_write_all || anfs_die_next "cim network address sync" \
    "a router did not take it, and may let in what is closed now: $1"
}

cmd_network_address_list() {
  cim_address_ready
  cim_site_say
  cim_public_py list | _ANFS_TABLE_TONES="attached=32 held=36 closed=33 free=2" anfs_table
}

cmd_network_address_allocate() {
  local a how
  cim_address_ready
  cim_site_lock
  cim_address_py allocate "$1" "$2" "${CLI_OPT[address]:-}" "${CLI_OPT[pool]:-}"
  read -r a how <<< "$REPLY"
  if [[ "$how" == new ]]; then anfs_item "$a" allocated "$1's $2; it goes to no VM and is closed"
  else anfs_item "$a" unchanged "$1's $2 already"
  fi
}

cmd_network_address_release() {
  local a to
  cim_address_ready
  cim_site_lock
  cim_address_py owned "$1" "$2"
  read -r a to <<< "$REPLY"
  # closed on every member first: only then is it anybody's
  if [[ "$to" != - ]]; then
    cim_address_routers
    cim_public_lock
    cim_address_py detach "$1" "$2"
    cim_address_write "$a goes to no VM any more, and stays $1's until they have"
  fi
  cim_address_py release "$1" "$2"
  anfs_item "$a" released "given out again after every other that is free"
}

cmd_network_address_set() {
  cim_address_ready
  cim_site_lock
  [[ ! -t 0 ]] || cli_usage_err 'what the owner has is read from standard input, as JSON (cim help network address set)'
  cim_address_routers
  cim_public_lock
  cim_address_py set "$1"
  cim_address_write "what $1 has is kept"
}

cmd_network_address_sync() {
  # not the site's lock: it changes nothing cim keeps, and a router can lose its table while an apply of
  # another entry runs. What it writes is in turn with the other writers (cim_public_lock)
  cim_address_ready
  cim_address_routers
  cim_address_write "the table is kept"
}
