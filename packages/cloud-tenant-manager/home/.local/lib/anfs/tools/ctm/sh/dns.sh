# ctm: a tenant's DNS, its commands and all they need (sh/dns.py asks the server). Sourced by ctm where its
# commands are declared: _tenant and _site are ctm's.
#
#   tenant.yml's domains:                      what the operator gave the tenant; ctm dns-grant writes it
#   $ANFS_CTM_STATE_HOME/sites/<site>/dns.lock one change at a time. Nothing else is kept here: the server has it all

cli_group dns-grant "The domains a tenant may have DNS zones in"
cli_cmd "dns-grant list" "The domains each tenant was given" \
  --table "DOMAIN:domain TENANT:tenant" --example "ctm dns-grant list"
cli_cmd "dns-grant create" "Give a tenant a domain: it, and every name in it, is the tenant's to use

For the operator, in tenant.yml (domains:). Refused: a domain outside what the site gives names of, one that is
reserved, one that meets another tenant's, and one that the public DNS has names in, as ours would hide
them. Our own network has to send the domain to the site's DNS server too, once: that is said, and not done." \
  "${_tenant[@]}" --arg "domain: The domain: acme.example.com" "${_site[@]}" \
  --example "ctm dns-grant create acme acme.example.com"
cli_cmd "dns-grant remove" "Take a domain back

Refused while the tenant has a zone in it." --changes \
  --opt "-n --dry-run: Say what would be done; change nothing" \
  "${_tenant[@]}" --arg "domain: The domain" "${_site[@]}" \
  --example "ctm dns-grant rm acme acme.example.com"
cli_group dns-zone "A tenant's DNS zones: its own domains, answered on our network"
cli_cmd "dns-zone list" "A tenant's zones, at each of its sites that has DNS" "${_tenant[@]}" \
  --table "ZONE:name SITE:site RECORDS:records# SERVER:server :nameservers[] :serial#" \
  --example "ctm dns-zone list acme"
cli_cmd "dns-zone show" "One zone: how many records it has, who answers for it" \
  "${_tenant[@]}" --arg "zone: The zone" "${_site[@]}" \
  --detail "name:Name site records# server nameservers[] serial#" \
  --example "ctm dns-zone show acme acme.example.com"
cli_cmd "dns-zone create" "A new zone, at once

A domain the tenant was given, or a name in one; the records go in it (ctm dns-record create). One zone is not inside
another." \
  "${_tenant[@]}" --arg "zone: The zone: acme.example.com" "${_site[@]}" \
  --example "ctm dns-zone create acme acme.example.com"
cli_cmd "dns-zone remove" "Remove a zone

Refused while it has records: --force removes them too." --changes --host \
  --opt "-n --dry-run: Say what would be done; change nothing" \
  --opt "-f --force: With every record in it" \
  "${_tenant[@]}" --arg "zone: The zone" "${_site[@]}" \
  --example "ctm dns-zone rm acme acme.example.com"
cli_group dns-record "The records in a tenant's DNS zones"
_record=(--arg "zone: The zone" --arg "name: The name in it: www, a.b, * (every other), or @ for the zone itself" --arg "type: A, AAAA, CNAME, TXT, MX or SRV")
_value="--value VALUE...: An address, a host's full name, a text, 10 mail.example.com (MX), 10 5 443 web.example.com (SRV)"
cli_cmd "dns-record list" "A zone's records" "${_tenant[@]}" --arg "zone: The zone" \
  --table "NAME:name TYPE:type TTL:ttl# VALUES:text :data{} :fqdn :site" \
  --example "ctm dns-record list acme acme.example.com"
cli_cmd "dns-record show" "One record" "${_tenant[@]}" "${_record[@]}" "${_site[@]}" \
  --detail "name:Name zone type ttl# values[] fqdn site" \
  --example "ctm dns-record show acme acme.example.com www A"
cli_cmd "dns-record create" "A new record, at once

One of a type for each name, with all its values. An address that an instance keeps is a static one (ctm
public-address): a dynamic one changes, and no record follows it." \
  "${_tenant[@]}" "${_record[@]}" "${_site[@]}" --opt "$_value" \
  --opt "--ttl SECONDS: How long a resolver may keep it: 30 to 86400 (default 300)" \
  --example "ctm dns-record create acme acme.example.com www A --value 192.0.2.10"
cli_cmd "dns-record update" "Change a record's values or its TTL

At once; who asked before keeps the old one for its TTL. The values given are all it has." \
  "${_tenant[@]}" "${_record[@]}" "${_site[@]}" --opt "$_value" \
  --opt "--ttl SECONDS: How long a resolver may keep it: 30 to 86400" \
  --example "ctm dns-record update acme acme.example.com www A --value 192.0.2.11"
cli_cmd "dns-record remove" "Remove a record" --changes --host \
  --opt "-n --dry-run: Say what would be done; change nothing" \
  "${_tenant[@]}" "${_record[@]}" "${_site[@]}" \
  --example "ctm dns-record rm acme acme.example.com www A"
unset _record _value
cli_topic dns "Domains, zones and records: whose a name is, and on the door"

topic_dns() {
  cat <<'TOPIC'
A tenant's names on our own network, as with Amazon's Route 53. Nothing of it is on
the internet.

  ctm dns-grant create acme acme.example.com                  the operator, once
  ctm dns-zone create acme acme.example.com
  ctm dns-record create acme acme.example.com www A --value 192.0.2.10
  ctm dns-record create acme acme.example.com @ TXT --value "any text"
  ctm dns-record create acme acme.example.com '*.dev' CNAME --value www.acme.example.com

grant     a domain the operator gave the tenant, in tenant.yml (domains:). It, and every
          name in it, is that tenant's. What is refused to a tenant is refused in
          the same words, whether it is reserved, another's or not given.
zone      a domain with records: one that was given, or a name in one. A zone is not
          inside another; a record's name may have dots.
record    one for each name and type, with all its values. A, AAAA, CNAME (one value, and
          the only record of its name, never @), TXT (as it is, without quotes), MX,
          SRV. A name that is not there is kept as such by resolvers for a minute.
limits    20 zones a tenant, 500 records a zone, 20 values a record, 2048 characters
          a text.

WHO ANSWERS

The site's DNS server, which cim runs and offers (cim cluster offer's dns). A machine finds the
names once its resolver sends the domain there: on the home network the gateway forwards
it, one line for each domain given. An instance asks whom its network names (dns:).

Nothing of it is in ctm's state: the server has the zones, the records, and whose each
zone is. Sites that are offered the same server share its names: one taken at a site is
taken at all, and a tenant at two sites has its own zones at each.

ON THE DOOR (ctm help door). Each acts at once: no plan, no apply

  ctm.dns_zone.list {tenant, site}        [{name, site, records, server, nameservers, serial}]
  ctm.dns_zone.show, create {tenant, zone, site}      the same of one
      Fails: zone invalid, refused (not its to have), taken, quota, unknown
  ctm.dns_zone.remove {tenant, zone, force, site}     Fails: zone unknown, not_empty
  ctm.dns_record.list {tenant, zone, site}
      [{name, type, ttl, text, data: {values: [..]}, fqdn, site}]   text: the values, to be read
  ctm.dns_record.show {tenant, zone, name, type, site}
  ctm.dns_record.create {tenant, zone, name, type, value: [..], ttl, site}
      Fails: zone unknown; name invalid, taken, quota; type invalid, taken (a CNAME and
      another); value invalid, required; ttl invalid
  ctm.dns_record.update {.., value: [..], ttl}        its result has changed: [ttl, values]
  ctm.dns_record.remove {tenant, zone, name, type, site}      Fails: name unknown

Any may fail with field site: unsupported (the site has no DNS for tenants), unavailable (it
has, and the server does not answer now: nothing is changed), unconfirmed (look before trying again), refused, locked (75: ask again).
dns-grant is the operator's and not on the door.
TOPIC
}

# The domains the tenant may have zones in: those of its own files
complete_zone() {
  ctm_ref "${CLI_COMPLETE_ARGS[0]:-}" 2>/dev/null || return 0
  yq -r '.domains // [] | .[]' "$DIR/tenant.yml" 2>/dev/null || true
}
complete_domain() { complete_zone; }

# The tenant and the site, and the DNS server that offers, into DNS_AT; the end when it has none.
# Usage: _dns_site <tenant>
_dns_site() {
  local OFFER
  ctm_ref_die "$1"; ctm_site
  _dns_offered \
    || cli_field_err --exit 1 site "$(_dns_none)" "$SITE has no DNS for tenants$(! _dns_had || echo " now"): $(yq -p=json -oy -r '.dns.why // "cim does not offer it"' <<< "$OFFER"); nothing is done"
}

# Whether SITE has DNS for tenants at all, by OFFER: a server that does not answer now is one. The code of a refusal
# when it cannot be used: unavailable, or unsupported at a site that has none (or whose cim knows of none)
_dns_had() { yq -p=json -e '.dns != null and .dns.offered != false' <<< "$OFFER" >/dev/null 2>&1; }
_dns_none() { if _dns_had; then echo unavailable; else echo unsupported; fi; }

# The DNS server SITE offers, into DNS_AT; 1 when there is none. OFFER: the offer
_dns_offered() {
  ctm_offer "" dns
  DNS_AT="$(yq -p=json -o=json -I=0 '.dns' <<< "$OFFER")"
  [[ "$(yq -p=json -oy '.dns.ok // false' <<< "$OFFER")" == true ]]
}

# Asked: dns.py's answer into DNS_SAID; 1 when it was refused. REF, SITE, DIR and DNS_AT known.
# Usage: ctm_dns <what> [<more of the request, JSON>]
ctm_dns() {
  local rc=0 domains="[]"
  # a tenant whose files are gone has none
  [[ ! -f "$DIR/tenant.yml" ]] || domains="$(yq -o=json -I=0 '.domains // []' "$DIR/tenant.yml")" || anfs_die_next "ctm validate $REF" "tenant.yml does not read"
  DNS_SAID="$(SITE="$SITE" O="$REF" G="$domains" L="$ANFS_CTM_STATE_HOME/sites/$SITE/dns.lock" F="$DNS_AT" M="${2:-"{}"}" yq -n -o=json -I=0 '
    {"site": strenv(SITE), "owner": strenv(O), "domains": (strenv(G) | from_json), "lock": strenv(L), "offer": (strenv(F) | from_json)} * (strenv(M) | from_json)' \
    | ctm_py dns "$1")" || rc=$?
  [[ "$DNS_SAID" == "{"* ]] || anfs_die "dns.py failed (a bug of ctm's)"
  return "$rc"
}

# The same, and the end when it is refused
_dns_or_no() { ctm_dns "$@" || _dns_no; }

# DNS_SAID's refusal, and the end
_dns_no() {
  cli_field_err --exit "$(_dns .error.exit)" "$(_dns .error.field)" "$(_dns .error.code)" "$(_dns .error.why)"
}

# A value of DNS_SAID. Usage: _dns <yq path>
_dns() { yq -p=json -oy -r "$1" <<< "$DNS_SAID"; }

# The tenant's zones at SITE, by dns.py's answer, into REPLY, by spaces; 1 when the server could not be asked
ctm_dns_zones() {
  ctm_dns zones || return 1
  REPLY="$(_dns '.rows | map(.name) | join(" ")')"
}

# A request's JSON of what was typed. Usage: _dns_json <zone> [<name> <type>]
_dns_json() {
  local dry=false
  ! anfs_dry_run || dry=true
  Z="$1" N="${2:-}" T="${3:-}" D="$dry" F="${CLI_OPT[force]:-false}" L="${CLI_OPT[ttl]:-}" V="${CLI_OPT[value]:-}" W="${CLI_OPT[value]+set}" \
    yq -n -o=json -I=0 '{"zone": strenv(Z), "name": strenv(N), "type": strenv(T), "dry": (strenv(D) == "true"), "force": (strenv(F) == "true"),
      "ttl": (strenv(L) | select(. != "") // null), "values": (strenv(V) | split("\n") | map(select(. != "")))}
      | (select(strenv(W) != "set") | .values) = null'
}

# --- The grants ---------------------------------------------------------------------------------

cmd_dns_grant_list() {
  local d f
  for f in "$ANFS_CTM_TENANTS_DIR"/*/*/tenant.yml; do
    [[ -f "$f" ]] || continue
    d="${f%/tenant.yml}" d="${d#"$ANFS_CTM_TENANTS_DIR"/}"
    while IFS= read -r f; do [[ -z "$f" ]] || anfs_row "$f" "$d"; done < <(yq -r '.domains // [] | .[]' "$f" 2>/dev/null)
  done | anfs_table
}

# tenant.yml with its domains changed: no apply is due for it. Usage: _dns_grant_put <yq expression> <what by hand>
_dns_grant_put() {
  local f text s
  local -A fp=()
  while IFS= read -r s; do [[ -z "$s" ]] || { local SITE="$s"; ctm_lock; fp[$s]="$(ctm_fp)"; }; done < <(ctm_sites)
  f="$(realpath "$DIR/tenant.yml")"
  ctm_yaml "$f" || anfs_die_next "ctm validate $REF" "tenant.yml does not read: $REPLY"
  text="$(yq "$1" "$f")"
  ctm_file_put "$f" "$text" "$(yq -p=json -o=json -I=0 "$1" <<< "$REPLY")" "$2" || anfs_die "$(anfs_display "$f") could not be written"
  for s in "${!fp[@]}"; do local SITE="$s"; ctm_record_keep "${fp[$s]}"; done
}

cmd_dns_grant_create() {
  local others="[]" f d
  _dns_site "$1"
  # two at once would not see each other
  ctm_lock_dir "$ANFS_CTM_STATE_HOME/grants" "the tenants' domains" 300
  for f in "$ANFS_CTM_TENANTS_DIR"/*/*/tenant.yml; do
    d="${f%/tenant.yml}" d="${d#"$ANFS_CTM_TENANTS_DIR"/}"
    ctm_yaml "$f" || anfs_die_next "ctm validate $d" "which domains $d has is not known: $REPLY"
    others="$(D="$REPLY" R="$d" yq -p=json -o=json -I=0 '. + [{"ref": strenv(R), "domains": ((strenv(D) | from_json | .domains) // [])}]' <<< "$others")"
  done
  _dns_or_no given "$(N="$2" O="$others" R="${_CTM_RESOLVERS:-$ANFS_CTM_DNS}" yq -n -o=json -I=0 '{"domain": strenv(N), "others": (strenv(O) | from_json),
    "resolvers": (strenv(R) | split(" ") | map(select(. != "")))}')"
  export D
  D="$(_dns .domain)"
  _dns_grant_put '.domains = ((.domains // []) + [strenv(D)])' "add $D to domains"
  anfs_item "$D" created "$REF may have zones in it"
  anfs_note "our network finds its names once the gateway forwards $D to $(yq -p=json -oy -r .server <<< "$DNS_AT")"
  anfs_result tenant "$REF" domain "$D" server "$(yq -p=json -oy -r .server <<< "$DNS_AT")"
  anfs_next "ctm dns-zone create $REF $D"
}

cmd_dns_grant_remove() {
  local has
  export D="${2%.}"
  ctm_ref_die "$1"
  [[ "$(yq '.domains // [] | any_c(. == strenv(D))' "$DIR/tenant.yml")" == true ]] || cli_field_err --exit 1 --next "ctm dns-grant list" domain unknown "$REF was not given $D"
  _dns_site "$1"
  _dns_or_no zones "$(yq -n -o=json -I=0 '{"domain": strenv(D)}')"
  has="$(_dns '.rows | map(.name) | join(" ")')"
  [[ -z "$has" ]] || cli_field_err --exit 1 --next "ctm dns-zone list $REF" domain not_empty "$REF has a zone in it: $has"
  if anfs_dry_run; then
    anfs_change "$D" remove plan "no more $TENANT's"
    anfs_changes_end "$REF: $D"
    return
  fi
  _dns_grant_put '.domains -= [strenv(D)]' "take $D out of domains"
  anfs_change "$D" remove done "no more $TENANT's"
  anfs_result tenant "$REF" domain "$D" state removed
  anfs_changes_end "$REF: $D is taken back; the gateway's forward of it goes too"
}

# --- Zones ---------------------------------------------------------------------------------------

# dns.py's rows, a line of JSON each, from each of the tenant's sites that has DNS; what two sites with one server
# both say, once. The end when no site has any, or none knows what is asked. Usage: _dns_each <what> [<request, JSON>]
_dns_each() {
  local OFFER rows="" any=false code=unsupported
  DNS_SAID=""
  while IFS= read -r SITE; do
    _dns_offered || { ! _dns_had || code=unavailable; continue; }
    if ctm_dns "$@"; then any=true rows+="$(_dns '.rows[] | @json')"$'\n'; fi
  done < <(ctm_sites)
  if ! $any; then
    [[ -n "$DNS_SAID" ]] || cli_field_err --exit 1 site "$code" "$REF is at no site that has DNS for tenants$([[ "$code" == unsupported ]] || echo " now")"
    _dns_no
  fi
  awk 'NF { k = $0; sub(/"site":"[^"]*"/, "", k); if (!had[k]++) print }' <<< "$rows"
}

cmd_dns_zone_list() {
  ctm_ref_die "$1"
  local rows
  rows="$(_dns_each zones)" || exit
  _dns_table '[.name, .site, .records, .server, (.nameservers | join(" ")), .serial]' <<< "$rows"
}

# JSON rows as the running list's. Usage: _dns_table <yq's list of a row's fields>
_dns_table() {
  local -a row
  { grep . || true; } | jq -r --arg us $'\x1f' "$1 | map(tostring) | join(\$us)" | while IFS=$'\x1f' read -r -a row; do anfs_row "${row[@]}"; done | anfs_table
}

cmd_dns_zone_show() {
  local k
  _dns_site "$1"
  _dns_or_no zone "$(_dns_json "$2")"
  for k in name site records server serial; do anfs_field "$k" "$(K="$k" _dns '.[strenv(K)]')"; done
  mapfile -t k < <(_dns '.nameservers[]')
  anfs_items nameservers "${k[@]}"
  anfs_detail
}

cmd_dns_zone_create() {
  _dns_site "$1"
  _dns_or_no zone-create "$(_dns_json "$2")"
  anfs_item "$(_dns .name)" created "answered at $(_dns .server)"
  anfs_result tenant "$REF" site "$SITE" name "$(_dns .name)" records# "$(_dns .records)" server "$(_dns .server)" nameservers[] "$(_dns '.nameservers[]')" serial# "$(_dns .serial)"
  anfs_next "ctm dns-record create $REF $(_dns .name) www A --value ADDRESS"
}

cmd_dns_zone_remove() {
  _dns_site "$1"
  _dns_or_no zone-remove "$(_dns_json "$2")"
  if anfs_dry_run; then
    anfs_change "$(_dns .name)" remove plan "$(_dns .records) records"
    anfs_changes_end "$REF at $SITE: $(_dns .name)"
    return
  fi
  anfs_change "$(_dns .name)" remove done "$(_dns .records) records"
  anfs_result tenant "$REF" site "$SITE" name "$(_dns .name)" records# "$(_dns .records)" state removed
  anfs_changes_end "$REF at $SITE: $(_dns .name) is gone"
}

# --- Records -------------------------------------------------------------------------------------

cmd_dns_record_list() {
  ctm_ref_die "$1"
  local rows
  rows="$(_dns_each records "$(Z="$2" yq -n -o=json -I=0 '{"zone": strenv(Z)}')")" || exit
  # the values again as JSON: a text has spaces, at which a list's field is cut, and an older anfs takes an object alone
  _dns_table '[.name, .type, .ttl, (.values | join(", ")), ({values} | tojson), .fqdn, .site]' <<< "$rows"
}

# A record of DNS_SAID as a result. Usage: _dns_record_result [<key> <value>]...
_dns_record_result() {
  anfs_result tenant "$REF" site "$SITE" zone "$(_dns .zone)" name "$(_dns .name)" type "$(_dns .type)" ttl# "$(_dns .ttl)" values[] "$(_dns '.values[]')" fqdn "$(_dns .fqdn)" "$@"
}

cmd_dns_record_show() {
  local k
  _dns_site "$1"
  _dns_or_no records "$(_dns_json "${@:2}")"
  for k in name zone type ttl fqdn site; do anfs_field "$k" "$(K="$k" _dns '.rows[0][strenv(K)]')"; done
  mapfile -t k < <(_dns '.rows[0].values[]')
  anfs_items values "${k[@]}"
  anfs_detail
}

cmd_dns_record_create() {
  _dns_site "$1"
  _dns_or_no record-create "$(_dns_json "${@:2}")"
  anfs_item "$(_dns .fqdn)" created "$(_dns '.type + " " + (.values | join(", "))')"
  _dns_record_result
}

cmd_dns_record_update() {
  local changed
  [[ -n "${CLI_OPT[value]+set}${CLI_OPT[ttl]+set}" ]] || cli_field_err value required "say what to change: --value or --ttl"
  _dns_site "$1"
  _dns_or_no record-update "$(_dns_json "${@:2}")"
  changed="$(_dns '.changed[]')"
  anfs_item "$(_dns .fqdn)" "$([[ -n "$changed" ]] && echo updated || echo unchanged)" "$(_dns '.type + " " + (.values | join(", "))')"
  _dns_record_result changed[] "$changed"
}

cmd_dns_record_remove() {
  _dns_site "$1"
  _dns_or_no record-remove "$(_dns_json "${@:2}")"
  anfs_change "$(_dns .fqdn)" remove "$(anfs_dry_run && echo plan || echo done)" "$(_dns '.type + " " + (.values | join(", "))')"
  anfs_dry_run || _dns_record_result state removed
  anfs_changes_end "$REF at $SITE: $(_dns .fqdn)$(anfs_dry_run || echo " is gone")"
}
