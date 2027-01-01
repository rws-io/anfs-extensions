# ctm: the images a tenant's instances are made from, its own among them (sh/images.py), as its commands
# use them. An own image is saved and removed by cim (cim cluster image), on the VM's node: ctm's token
# has no right to either. The image's file is its only record, which cim's offer lists. Sourced by ctm;
# functions only.

# Asked: images.py's answer into IMAGES; its refusal is the end. OFFER known. Usage: ctm_images <what> [<more of the request, JSON>]
ctm_images() {
  IMAGES="$(T="${TENANT:-}" O="$OFFER" M="${2:-"{}"}" yq -n -o=json -I=0 \
    '{"tenant": strenv(T), "offer": (strenv(O) | from_json)} * (strenv(M) | from_json)' | python3 -IB "$ANFS_CTM_LIB_HOME/sh/images.py" "$1")" \
    || anfs_die "images.py failed (a bug of ctm's)"
  [[ "$(ctm_i '.error | tag')" == '!!null' ]] \
    || cli_field_err --exit "$(ctm_i .error.exit)" "$(ctm_i .error.field)" "$(ctm_i .error.code)" "$(ctm_i .error.why)"
}

# A value of IMAGES. Usage: ctm_i <yq path>
ctm_i() { yq -p=json -oy -r "$1" <<< "$IMAGES"; }

# What the tenant has and wants, for images.py. DOC and MODEL known. Usage: _image_of <name> [<quota>]
_image_of() {
  D="$DOC" M="$MODEL" I="$1" Q="${2:-0}" yq -n -o=json -I=0 '{"name": strenv(I), "quota": (strenv(Q) | to_number),
    "instances": ((strenv(D) | from_json | .instances) // {}), "made": ((strenv(M) | from_json | .instances) // {})}'
}

# The tenant at its site, its file into DOC and the last apply's into MODEL
_image_tenant() {
  ctm_ref_die "$1"; ctm_site
  ctm_yaml "$DIR/$SITE.yml" || anfs_die_next "ctm validate $REF" "$(anfs_display "$DIR/$SITE.yml") does not read: $REPLY"
  DOC="$REPLY"
}

# cim asked for it; its refusal is the end, in its words. Usage: _image_cim <create|remove> <name> [<option>...]
_image_cim() {
  local err rc=0 why
  err="$(mktemp)"
  cim cluster image "$1" "$TENANT" "$2" "${@:3}" --site "$SITE" >/dev/null 2>"$err" </dev/null || rc=$?
  why="$({ grep -v '^next: ' "$err" || true; } | tail -n 1)"; rm -f "$err"
  why="${why#cim: }"
  case "$rc" in
    0) return 0 ;;
    65) cli_field_err --exit 1 name refused "$why" ;;
    69) cli_field_err --exit 69 site unavailable "$why" ;;
    75) cli_field_err --exit 75 name busy "$why" ;;
    *) cli_field_err --exit 1 --next "ctm image list --tenant $REF --site $SITE" name failed "${why:-cim did not say why}" ;;
  esac
}

cmd_image_list() {
  local -a row
  SITE="${CLI_OPT[site]:-}" TENANT=""
  if [[ -n "${CLI_OPT[tenant]:-}" ]]; then ctm_ref_die "${CLI_OPT[tenant]}"; ctm_site
  else
    [[ -n "$SITE" ]] || cli_field_err site required "say the site: --site SITE"
    [[ "$SITE" =~ ^[a-z][a-z0-9-]*$ ]] || cli_field_err site invalid "$SITE is not a site's name"
  fi
  ctm_offer
  ctm_images list
  US="$ANFS_US" ctm_i '.rows[] | [.name, .latest, .kind, .disk // "", .size // "", .created // ""] | map(tostring) | join(strenv(US))' \
    | while IFS="$ANFS_US" read -r -a row; do anfs_row "${row[@]}"; done | anfs_table
}

cmd_image_show() {
  local k
  local -a made
  _image_tenant "$1"
  ctm_offer
  ctm_made
  ctm_images show "$(_image_of "$2")"
  for k in name latest disk size created; do anfs_field "$k" "$(K="$k" ctm_i '.rows[0][strenv(K)] // ""')"; done
  anfs_field tenant "$REF"
  anfs_field site "$SITE"
  mapfile -t made < <(ctm_i '.rows[0].instances[]')
  anfs_items instances "${made[@]}"
  anfs_detail
}

cmd_image_create() {
  local name="$2" inst="${CLI_OPT[instance]:-}" quota runs
  [[ -n "$inst" ]] || cli_field_err instance required "say the instance it is made of: --instance NAME"
  anfs_dry_run || ctm_outlive
  ctm_ref_die "$1"; ctm_site; ctm_lock
  ctm_yaml "$DIR/$SITE.yml" && I="$inst" yq -p=json -e '.instances // {} | has(strenv(I))' <<< "$REPLY" >/dev/null 2>&1 \
    || cli_field_err --exit 1 --next "ctm instance list $REF" instance unknown "$REF has no instance $inst at $SITE"
  _instance_there "$inst"
  [[ -n "${VM[$inst]:-}" ]] || cli_field_err --exit 1 --next "ctm plan $REF" instance pending "$inst is not made yet: ctm apply makes it; nothing is done"
  _instance_own "$inst"
  ctm_request
  ctm_model check
  ctm_refuse "$REF, as its files are"
  quota="$(_a .images)"
  ctm_way_in
  ctm_images create "$(_image_of "$name" "$quota")"
  if anfs_dry_run; then
    anfs_change "$name" create plan "of $inst (VM ${VM[$inst]}), which is shut down and started again"
    anfs_changes_end "$REF at $SITE: $name"
    return
  fi
  ! anfs_json_lines || anfs_info "$name: being saved of $inst"
  _image_cim create "$name" --vm "${VM[$inst]}"
  ctm_offer
  ctm_images show "$(_image_of "$name")"
  anfs_change "$name" create done "of $inst, $(ctm_i .rows[0].disk) disk, $(( $(ctm_i .rows[0].size) >> 20 )) MiB kept"
  runs="$(ctm_m '.instances[strenv(N)].running')"
  declare -gA ANSWERS=()
  [[ "$runs" != true ]] || _answers "$inst"
  anfs_result tenant "$REF" site "$SITE" name "$name" instance "$inst" disk "$(ctm_i .rows[0].disk)" size# "$(ctm_i .rows[0].size)" \
    created "$(ctm_i .rows[0].created)" answers? "$(sed 's/unseen//' <<< "${ANSWERS[$inst]:-}")"
  anfs_changes_end "$REF at $SITE: $name is saved" "ctm instance create $REF <name> --image $name --disk $(ctm_i .rows[0].disk) ..."
}

cmd_image_remove() {
  local name="$2" n
  anfs_dry_run || ctm_outlive
  _image_tenant "$1"
  ctm_lock
  ctm_made
  ctm_offer
  ctm_images remove "$(_image_of "$name")"
  n="$(ctm_i '.rows[0].instances | length')"
  if anfs_dry_run; then
    anfs_change "$name" remove plan "for good; the $n made from it stay as they are"
    anfs_changes_end "$REF at $SITE: $name"
    return
  fi
  _image_cim remove "$name"
  anfs_change "$name" remove done "for good; the $n made from it stay as they are"
  anfs_result tenant "$REF" site "$SITE" name "$name" state removed
  anfs_changes_end "$REF at $SITE: $name is gone"
}

# How many images the tenant has at SITE, by OFFER: a number, or ? when that is not known now.
# Usage: ctm_images_count <tenant's name>
ctm_images_count() {
  T="$1" yq -p=json -oy -r '.images | select(.ok == true or .offered == false) | (.own // [] | map(select(.owner == strenv(T))) | length)' <<< "$OFFER" | grep . || echo '?'
}

# How many images the tenant has at SITE, asked of that alone, into REPLY; "" where the site keeps no tenants'
# images, or does not say within 5 seconds (or its cim cannot be asked so). Usage: ctm_images_had <tenant's name>
ctm_images_had() {
  local OFFER
  REPLY="$(ctm_offer 5 images 2>/dev/null; jq -r --arg t "$1" \
    '.images | select(.ok == true and has("own")) | [.own[] | select(.owner == $t)] | length' <<< "$OFFER")" || REPLY=""
}
