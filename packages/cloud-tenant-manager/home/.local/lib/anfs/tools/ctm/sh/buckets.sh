# ctm: a tenant's buckets and their keys (sh/buckets.py, which asks Garage), as its commands use them.
# Sourced by ctm; functions only.
#
#   $ANFS_CTM_STATE_HOME/sites/<site>/buckets.json   the site's list: whose each name is (<env>/<tenant>), and its keys' IDs

_buckets_list() { printf '%s/sites/%s/buckets.json\n' "$ANFS_CTM_STATE_HOME" "$SITE"; }

# What each site's list says a tenant has of storage, in GiB: {<site>: <n>}. Usage: ctm_buckets_used <env>/<tenant>
ctm_buckets_used() {
  local f n out=""
  local -a files=()
  for f in "$ANFS_CTM_STATE_HOME"/sites/*/buckets.json; do [[ ! -f "$f" ]] || files+=("$f"); done
  if (( ${#files[@]} > 0 )); then
    # in the files' order, a number for each
    while IFS= read -r n; do
      f="${files[0]%/buckets.json}"; files=("${files[@]:1}")
      out+="${out:+, }\"${f##*/}\": $n"
    done < <(O="$1" yq -p=json -oy '[.buckets[] | select(.owner == strenv(O)) | .max_size] | .[] as $n ireduce (0; . + $n)' "${files[@]}" | grep -v '^---$')
    (( ${#files[@]} == 0 )) || return
  fi
  printf '{%s}\n' "$out"
}

# The names of a tenant's buckets, at each site. Usage: ctm_buckets_names <env>/<tenant>
ctm_buckets_names() {
  local f
  for f in "$ANFS_CTM_STATE_HOME"/sites/*/buckets.json; do
    [[ ! -s "$f" ]] || O="$1" yq -p=json -oy -r '.buckets | to_entries | .[] | select(.value.owner == strenv(O)) | .key' "$f"
  done
}

# How many buckets a tenant has at SITE. Usage: ctm_buckets_count <env>/<tenant>
ctm_buckets_count() {
  local f
  f="$(_buckets_list)"
  [[ -s "$f" ]] || { echo 0; return; }
  O="$1" yq -p=json -oy '[.buckets[] | select(.owner == strenv(O))] | length' "$f"
}

# What the site offers of storage, into STORED; the end when it has none. Usage: ctm_stored
ctm_stored() {
  local OFFER
  ctm_offer "" buckets
  [[ "$(yq -p=json -oy '.buckets.ok // false' <<< "$OFFER")" == true ]] \
    || cli_field_err --exit 1 site unavailable "$SITE has no storage now: $(yq -p=json -oy -r '.buckets.why // "cim does not offer it"' <<< "$OFFER"); nothing is done"
  STORED="$(yq -p=json -o=json -I=0 '.buckets' <<< "$OFFER")"
}

# Asked: buckets.py's answer into BUCKETS; 1 when it was refused. REF, SITE and STORED known.
# Usage: ctm_buckets <what> [<more of the request, JSON>]
ctm_buckets() {
  local rc=0
  BUCKETS="$(SITE="$SITE" O="$REF" L="$(_buckets_list)" F="${STORED:-null}" M="${2:-"{}"}" yq -n -o=json -I=0 '
    {"site": strenv(SITE), "owner": strenv(O), "list": strenv(L), "offer": (strenv(F) | from_json)} * (strenv(M) | from_json)' \
    | ctm_py buckets "$1")" || rc=$?
  [[ "$BUCKETS" == "{"* ]] || anfs_die "buckets.py failed (a bug of ctm's)"
  if [[ "$BUCKETS" != *'"warnings": []}' ]]; then anfs_warn "$(ctm_b '.warnings | join("; ")')"; fi
  return "$rc"
}

# A value of BUCKETS. Usage: ctm_b <yq path>
ctm_b() { yq -p=json -oy -r "$1" <<< "$BUCKETS"; }

# BUCKETS's error, and the end
ctm_buckets_no() {
  cli_field_err --exit "$(ctm_b .error.exit)" "$(ctm_b .error.field)" "$(ctm_b .error.code)" "$(ctm_b .error.why)"
}
