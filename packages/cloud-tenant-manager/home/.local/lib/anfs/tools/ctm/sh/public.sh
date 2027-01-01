# ctm: a tenant's public addresses and what is open on them (sh/public.py, which asks cim), as its
# file's changes and its applies use it. Sourced by ctm; functions only.
#
#   $ANFS_CTM_STATE_HOME/sites/<site>/<env>/<tenant>/
#     public.json      what each instance has, as cim said last: what ctm's lists say
#     public.pending   there while a change is on its way, and after one that was not confirmed:
#                      the tenant is failed until an apply has given the routers all of it again

# Asked: public.py's answer into PUBLIC; 1 when it failed (its error in PUBLIC, ctm_public_no says it).
# REF and SITE known, ctm_made run. Usage: ctm_public <what> <the site's file, JSON> [<more of the request, JSON>]
ctm_public() {
  local d at="" n rc=0
  d="$(ctm_state_dir)"
  for n in "${!ADDRESS[@]}"; do at+="$n ${ADDRESS[$n]}"$'\n'; done
  PUBLIC="$(SITE="$SITE" O="${REF#*/}" F="${2:-null}" A="$at" D="$d" P="$$" M="${3:-"{}"}" yq -n -o=json -I=0 '
    {"site": strenv(SITE), "owner": strenv(O), "record": strenv(D) + "/public.json", "pending": strenv(D) + "/public.pending", "pid": strenv(P),
     "file": ((strenv(F) | from_json // {}) | pick(["instances", "public_addresses", "security_groups"])
       | with(select(.instances != null); .instances = (.instances | map_values(. // {} | pick(["public_address", "security_groups", "state"]))))),
     "at": ((strenv(A) | split("\n") | map(select(. != "") | split(" ") | {"key": .[0], "value": .[1]})) | from_entries // {})} * (strenv(M) | from_json)' \
    | ctm_py public "$1")" || rc=$?
  [[ "$PUBLIC" == "{"* ]] || anfs_die "public.py failed (a bug of ctm's)"
  return "$rc"
}

# A value of PUBLIC. Usage: ctm_p <yq path>
ctm_p() { yq -p=json -oy -r "$1" <<< "$PUBLIC"; }

# Whether what failed was done all the same: cim keeps it, and a router may not have it
ctm_public_done() { [[ "$(ctm_p '.error.done')" == true ]]; }

# PUBLIC's error, and the end. Usage: ctm_public_no <the field at fault> [<what was done or not>]
ctm_public_no() {
  local code why rc field=public_address
  code="$(ctm_p .error.code)" why="$(ctm_p .error.why)" rc="$(ctm_p .error.exit)"
  # what is wrong with the value asked for is its field's; what cim could not do is not
  [[ "$code" != exhausted && "$code" != unavailable ]] || field="$1"
  why="${2:+$2: }$why"
  case "$code" in
    unconfirmed) cli_field_err --exit "$rc" --next "ctm apply $REF" "$field" "$code" "$why" ;;
    *) cli_field_err --exit "$rc" "$field" "$code" "$why" ;;
  esac
}

# What an instance has now, by the record: "<address> <kind> <static name>", into REPLY.
# Usage: ctm_public_of <instance>
ctm_public_of() {
  local f
  f="$(ctm_state_dir)/public.json" REPLY=""
  [[ ! -s "$f" ]] || REPLY="$(I="$1" yq -p=json -oy -r '.instances[strenv(I)] | select(. != null) | .address + " " + .kind + " " + .name' "$f")"
}

# The same of every instance, by one reading, into PUBLIC_OF: for what lists them. Usage: ctm_public_all
ctm_public_all() {
  local f n v
  declare -gA PUBLIC_OF=()
  f="$(ctm_state_dir)/public.json"
  [[ -s "$f" ]] || return 0
  while IFS=$'\t' read -r n v; do [[ -z "$n" ]] || PUBLIC_OF[$n]="$v"; done \
    < <(yq -p=json -oy -r '.instances // {} | to_entries | .[] | select(.value != null) | .key + "\t" + .value.address + " " + .value.kind + " " + .value.name' "$f")
}

# The site's file changed and what it says done at once, REQUEST or DOC checked before. What is closed
# is closed before the file says so, what is opened after: a run that ends in between leaves nothing open
# that the file does not say. FILE and DOC as _instance_held leaves them.
# Usage: ctm_public_write <cim|file: which is first> <the file's new text> <what it says, JSON> <by hand> [<more of the request, JSON>]
ctm_public_write() {
  local first="$1" text="$2" want="$3" hand="$4" more="${5:-"{}"}" fp was ok=false
  fp="$(ctm_fp)" was="$(cat "$FILE"; printf x)"
  ctm_file_says "$FILE" "$text" "$want" "$hand"
  [[ "$first" == cim ]] || _ctm_public_put "$text" "$want" "$hand"
  if ctm_public begin "$want" "$more"; then
    ! ctm_public end "$want" || ok=true
    # some of it is done by then
    $ok || PUBLIC="$(yq -p=json -o=json -I=0 '.error.done = true | .error.code = "unconfirmed" | .error.exit = 1' <<< "$PUBLIC")"
  fi
  if ! $ok && ! ctm_public_done; then
    # nothing came of it: the file is as it was
    [[ "$first" == cim ]] || anfs_write_atomic "$FILE" "${was%x}" "$(stat -c %a "$FILE")" || anfs_warn "$(anfs_display "$FILE") says what is not so: it could not be written back"
    return 1
  fi
  [[ "$first" != cim ]] || _ctm_public_put "$text" "$want" "$hand"
  ctm_record_keep "$fp"
  $ok
}

_ctm_public_put() {
  ctm_file_put "$FILE" "$1" "$2" "$3" || anfs_die "$(anfs_display "$FILE") could not be written"
}
