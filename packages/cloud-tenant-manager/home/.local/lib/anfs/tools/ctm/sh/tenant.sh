# ctm: a tenant's files, the site's offer, the numbers given, the model made of them, and what ctm
# keeps of each tenant. Sourced by ctm; functions only.
#
#   $ANFS_CTM_TENANTS_DIR/<env>/<tenant>/tenant.yml, <site>.yml    what the operator declares
#   $ANFS_CTM_STATE_HOME/numbers                      <number> <env>/<tenant>, each ever applied
#   $ANFS_CTM_STATE_HOME/sites/<site>/<env>/<tenant>/ (0700)
#     terraform.tfstate   the only record of what exists (tofu.sh has the rest of the directory)
#     numbers.json        {<instance>: nn}: an instance keeps its number, so its VM ID and address
#     model.json          what the last apply was made from: what destroy takes down, files or not
#                         (an instance it lost keeps its number, in numbers.json, until it is gone).
#                         applied: {<instance>: GiB}, there until that apply has ended well: the
#                         disks as the last one that did left them
#     public.json, public.pending    its public addresses (public.sh)
#     record              <ok|failed|applying> <epoch> <fingerprint of the files> [<the apply's pid>]

# A tenant from what was typed ([<env>/]<tenant>, or its directory), into REF ENV TENANT DIR
ctm_ref() {
  local want="${1%/}" d
  local -a found=()
  [[ "$want" =~ ^[A-Za-z0-9._/-]+$ && "$want" != *..* ]] || cli_field_err --exit 1 --next "ctm list" tenant invalid "not a tenant's name: $want"
  for d in "$ANFS_CTM_TENANTS_DIR"/*/*/; do
    [[ -f "$d/tenant.yml" ]] || continue
    d="${d%/}"
    [[ "$d" != */"$want" ]] || found+=("$d")
  done
  (( ${#found[@]} > 0 )) || return 1
  (( ${#found[@]} == 1 )) || anfs_die "$want is in more than one environment: say <env>/$want"
  DIR="${found[0]}"; TENANT="${DIR##*/}"; d="${DIR%/*}"; ENV="${d##*/}"; REF="$ENV/$TENANT"
}

ctm_ref_die() {
  ctm_ref "$1" || cli_field_err --exit 1 --next "ctm list" tenant unknown "no tenant $1 in $(anfs_display "$ANFS_CTM_TENANTS_DIR")"
}

# A YAML file as one line of JSON, into REPLY; 1 when it does not read (REPLY: why)
ctm_yaml() {
  REPLY="$(yq -o=json -I=0 '.' "$1" 2>&1)" || { REPLY="${REPLY#Error: }"; REPLY="${REPLY%%$'\n'*}"; return 1; }
  # two documents would be two lines: one file is one document
  [[ "$REPLY" != *$'\n'* ]] || { REPLY="more than one document"; return 1; }
}

# YAML files read at once, one call for all, each as ctm_yaml has it, into YAML by its path. One that does not
# read, is not one document, or that yq warns of, is left out with all that were asked: ctm_doc reads those by themselves.
# Usage: ctm_yamls <file>...
ctm_yamls() {
  local f l
  local -a lines=()
  declare -gA YAML=()
  (( $# > 0 )) || return 0
  mapfile -t lines < <(yq -o=json -I=0 '{"f": filename, "d": .}' "$@" 2>&1)
  (( ${#lines[@]} == $# )) || return 0
  for l in "${lines[@]}"; do
    f="$1"; shift
    [[ "$l" == "{\"f\":\"$f\",\"d\":"*"}" ]] || { YAML=(); return 0; }
    l="${l#"{\"f\":\"$f\",\"d\":"}"
    YAML[$f]="${l%"}"}"
  done
}

# A file of those, into REPLY, or ctm_yaml's answer. Usage: ctm_doc <file>
ctm_doc() {
  if [[ -n "${YAML[$1]:-}" ]]; then REPLY="${YAML[$1]}"; else ctm_yaml "$1"; fi
}

# The tenant's sites, those of its <site>.yml files, a line each
ctm_sites() {
  local f
  for f in "$DIR"/*.yml; do
    [[ -f "$f" && "$f" != */tenant.yml ]] || continue
    f="${f##*/}"; printf '%s\n' "${f%.yml}"
  done
}

# The site a command is for, into SITE: --site, else the tenant's only one
ctm_site() {
  local -a sites
  mapfile -t sites < <(ctm_sites)
  SITE="${CLI_OPT[site]:-}"
  if [[ -n "$SITE" ]]; then
    [[ " ${sites[*]} " == *" $SITE "* ]] || cli_field_err --exit 1 site unknown "$REF has nothing at $SITE: no $(anfs_display "$DIR/$SITE.yml")"
  else
    (( ${#sites[@]} > 0 )) || anfs_die "$REF has no site's file: write $(anfs_display "$DIR")/<site>.yml"
    (( ${#sites[@]} == 1 )) || cli_field_err site required "$REF is at ${sites[*]}: say which, --site SITE"
    SITE="${sites[0]}"
  fi
}

ctm_state_dir() { printf '%s/sites/%s/%s\n' "$ANFS_CTM_STATE_HOME" "$SITE" "$REF"; }

# A part of ctm's that is Python (sh/<name>.py), its modules' bytecode and Python's own kept in ctm's cache: a host
# whose Python has none compiled them at each run. Usage: ctm_py <name> [<argument>...]
ctm_py() {
  python3 -I -X "pycache_prefix=$ANFS_CTM_CACHE_HOME/pycache" "$ANFS_CTM_LIB_HOME/sh/$1.py" "${@:2}"
}

# The files as model.py takes them, into REQUEST; what does not read, into BAD (a line each:
# file TAB rule TAB what)
ctm_request() {
  local f site others="" sites="" tenant=null ledger="" numbers="{}" was="{}" n r
  local -a at=() all=()
  BAD=""
  mapfile -t at < <(ctm_sites)
  for site in "${at[@]}"; do all+=("$DIR/$site.yml"); done
  for f in "$ANFS_CTM_TENANTS_DIR"/*/*/tenant.yml; do [[ ! -f "$f" ]] || all+=("$f"); done
  ctm_yamls "${all[@]}"
  if ctm_doc "$DIR/tenant.yml"; then tenant="$REPLY"; else BAD+="tenant.yml"$'\t'"yaml"$'\t'"$REPLY"$'\n'; fi
  for site in "${at[@]}"; do
    if ctm_doc "$DIR/$site.yml"; then f="$REPLY"; _anfs_json_q "$site"; sites+="${sites:+,}$REPLY:$f"
    else BAD+="$site.yml"$'\t'"yaml"$'\t'"$REPLY"$'\n'
    fi
  done
  for f in "$ANFS_CTM_TENANTS_DIR"/*/*/tenant.yml; do
    [[ -f "$f" && "$f" != "$DIR/tenant.yml" ]] || continue
    r="${f%/tenant.yml}"; r="${r#"$ANFS_CTM_TENANTS_DIR"/}"
    if ! ctm_doc "$f"; then BAD+="tenant.yml"$'\t'"number"$'\t'"whether another tenant has its number is not known: $r: $REPLY"$'\n'; continue; fi
    f="$REPLY"; _anfs_json_q "$r"
    others+="${others:+,}{\"ref\":$REPLY,\"file\":$f}"
  done
  if [[ -f "$ANFS_CTM_STATE_HOME/numbers" ]]; then
    while read -r n r; do
      [[ ! "$n" =~ ^[0-9]+$ ]] || ledger+="$n $r"$'\n'
    done < "$ANFS_CTM_STATE_HOME/numbers"
  fi
  if [[ -n "$SITE" ]]; then
    f="$(ctm_state_dir)/numbers.json"
    [[ ! -s "$f" ]] || numbers="$(<"$f")"
    f="$(ctm_state_dir)/model.json"
    [[ ! -s "$f" ]] || was="$(<"$f")"
  fi
  # shellcheck disable=SC2016 # yq's own
  REQUEST="$(REF="$REF" SITE="$SITE" T="$tenant" S="{$sites}" O="[$others]" L="$ledger" N="$numbers" W="$was" DNS="$ANFS_CTM_DNS" B="$(ctm_buckets_used "$REF")" \
    yq -n -o=json -I=0 '{"ref": strenv(REF), "site": strenv(SITE), "tenant": (strenv(T) | from_json),
      "sites": (strenv(S) | from_json),
      "others": (strenv(O) | from_json | map({"ref": .ref, "name": .file.name, "number": .file.number, "domains": (.file.domains // [])})),
      "ledger": ((strenv(L) | split("\n") | map(select(. != "") | {"key": sub(" .*", ""), "value": sub("^[0-9]+ ", "")}) | from_entries) // {}),
      "numbers": (strenv(N) | from_json), "was": (strenv(W) | from_json | .instances // {} | map_values(pick(["image_name", "image"]))),
      "stored": (strenv(B) | from_json), "dns": (strenv(DNS) | split(" ") | map(select(. != "")))}')"
}

# model.py's answer into ANSWER, its problems added to BAD
ctm_model() {
  ANSWER="$(ctm_py model "$1" <<< "$REQUEST")" || anfs_die "model.py failed (a bug of ctm's)"
  [[ "$ANSWER" == '{"problems": []'* ]] || BAD+="$(yq -p=json -oy -r '.problems[] | .[0] + "\t" + .[1] + "\t" + .[2]' <<< "$ANSWER")"
  BAD="${BAD%$'\n'}"
}

# Every problem said, then the end; the last line has the first one, for a caller that is given no
# other. With --plan there was a plan, so what is wrong now is new: 75. Usage: ctm_refuse <what is refused>
ctm_refuse() {
  local file rule what n=0 first=""
  [[ -n "$BAD" ]] || return 0
  while IFS=$'\t' read -r file rule what; do
    [[ -n "$file" ]] || continue
    n=$((n + 1)) first="${first:-$what}"
    if [[ "$file" == offer ]]; then anfs_warn "$what"; else anfs_warn "$(anfs_display "$DIR/$file"): $what"; fi
  done <<< "$BAD"
  what="$n problem$([[ $n == 1 ]] || echo s) (above)"
  ! anfs_json_lines || what="$first$([[ $n == 1 ]] || echo " (and $((n - 1)) more)")"
  what="$1: refused, $what; nothing is done"
  [[ -z "${CLI_OPT[plan]:-}" ]] || cli_field_err --exit 75 plan stale "$what"
  anfs_die "$what"
}

# The files' fingerprint: the tenant's and this site's
ctm_fp() {
  { cat "$DIR/tenant.yml" "$DIR/$SITE.yml"; } | sha256sum | cut -c1-16
}

# What the site offers, one JSON object from cim, into OFFER. All that ctm reads of cim's.
# Usage: ctm_offer [<seconds to wait for it>] [<the one item to ask>]. Of one item it is no offer of the rest: what only
# reads, or needs no more, asks so; a plan and an apply never. A cim that does not know the item (64) is asked for all
ctm_offer() {
  local err rc=0
  anfs_require cim "rws/cloud-infrastructure-manager, on the site's host"
  err="$(mktemp)"
  OFFER="$(${1:+timeout "$1"} cim cluster offer --site "$SITE" ${2:+--only "$2"} 2>"$err" </dev/null)" || rc=$?
  if (( rc == 64 )) && [[ -n "${2:-}" ]]; then rm -f "$err"; ctm_offer "${1:-}"; return; fi
  if (( rc != 0 )) || ! yq -p=json -e '.site' <<< "$OFFER" >/dev/null 2>&1; then
    rc="$(tail -n 3 "$err" | tr '\n' ' ')"; rm -f "$err"
    anfs_die "cim cluster offer --site $SITE gave no offer: ${rc:-no reason said}"
  fi
  rm -f "$err"
}

# The offer's token file, into TOKEN_FILE: readable, one user@realm!name=secret line, and ctm's own.
# Usage: ctm_token [<the offer's, when it was read already: file> <id>]
ctm_token() {
  local line id="${2:-}"
  TOKEN_FILE="${1:-}"
  (( $# > 0 )) || IFS=$'\t' read -r TOKEN_FILE id < <(yq -p=json -oy -r '(.account.token_file // "") + "\t" + (.account.token_id // "")' <<< "$OFFER") || true
  [[ -r "$TOKEN_FILE" ]] || anfs_fail 69 "ctm's token is not at ${TOKEN_FILE:-(the offer names no file)}: cim cluster apply makes it"
  IFS= read -r line < "$TOKEN_FILE" || true
  [[ "$id" == 'ctm@pve!ctm' && "$line" == "$id"=* ]] \
    || anfs_die "$(anfs_display "$TOKEN_FILE") does not hold ctm@pve!ctm's token: ctm uses no other"
}

# The way in to the cluster of the last apply's MODEL, as the site offers it now: its address and
# the token. A site that offers less than it did still gives these. Usage: ctm_way_in [<seconds>]
ctm_way_in() {
  local item
  ctm_offer "$@"
  for item in api account; do
    [[ "$(I="$item" yq -p=json -oy '.[strenv(I)].ok' <<< "$OFFER")" == true ]] \
      || anfs_die "$SITE does not offer $item: $(I="$item" yq -p=json -oy -r '.[strenv(I)].why // "no reason said"' <<< "$OFFER")"
  done
  MODEL="$(O="$OFFER" yq -p=json -o=json -I=0 '(strenv(O) | from_json) as $o | .endpoint = $o.api.endpoint | .insecure = ($o.api.insecure // false)' <<< "$MODEL")"
  ctm_token
}

# The way in for a read alone: the offer's api, and nothing else asked of the site. What ctm_pve needs of it into
# WAY_IN (its last argument). Usage: ctm_way_to_read [<seconds>]
ctm_way_to_read() {
  local ok why file id
  ctm_offer "${1:-}" api
  # an item that is not ok has its reason; of a whole offer the token is the account's
  IFS=$'\x1f' read -r ok why file id WAY_IN < <(US=$'\x1f' yq -p=json -oy -r '(.account.token_file // .api.token_file // "") as $f | (.account.token_id // .api.token_id // "") as $i
    | [.api.ok, .api.why // "no reason said", $f, $i, ({"endpoint": .api.endpoint, "insecure": (.api.insecure // false)} | to_json(0))] | map(tostring) | join(strenv(US))' <<< "$OFFER") || true
  [[ "$ok" == true ]] || anfs_die "$SITE does not offer api: $why"
  ctm_token "$file" "$id"
}

# Everything a plan or a test is made from, for the tenant typed: REF DIR SITE OFFER MODEL. The
# files and the quota first: a refusal by them asks no site
ctm_prepare() {
  ctm_ref_die "$1"
  ctm_site
  ctm_request
  ctm_model check
  ctm_refuse "$REF"
  ctm_offer
  REQUEST="$(O="$OFFER" yq -p=json -o=json -I=0 '.offer = (strenv(O) | from_json)' <<< "$REQUEST")"
  BAD=""
  ctm_model build
  ctm_refuse "$REF at $SITE"
  MODEL="$(yq -p=json -o=json -I=0 '.model' <<< "$ANSWER")"
  ctm_token
}

# A file of the tenant's as edited, put in its place, when it says what was checked and nothing else.
# Usage: ctm_file_put <file> <its new text> <what it is to say, JSON> <what to do by hand instead>
ctm_file_put() {
  local mode
  ctm_file_says "$@"
  mode="$(stat -c %a "$1")"
  # the hash of a password is its owner's alone to read
  [[ "$2" != *password_hash* ]] || mode=600
  anfs_write_atomic "$1" "$2"$'\n' "$mode" || return 1
}

ctm_file_says() {
  [[ "$(yq -o=json -I=0 'sort_keys(..)' <<< "$2" 2>/dev/null)" == "$(yq -p=json -o=json -I=0 'sort_keys(..)' <<< "$3")" ]] \
    || anfs_die "$(anfs_display "$1") could not be edited without changing more of it: $4 by hand"
}

# What the tenant has at SITE by ctm's records, made or half made, into MODEL (null: nothing was
# applied) and VM and ADDRESS, by an instance's name. One that is out of the files, or that an
# apply which failed left behind, is among them until an apply has removed it
ctm_made() {
  local d name vmid at n numbers=null
  declare -gA VM=() ADDRESS=()
  d="$(ctm_state_dir)" MODEL=null
  [[ -f "$d/model.json" ]] || return 0
  MODEL="$(<"$d/model.json")"
  [[ ! -s "$d/numbers.json" ]] || numbers="$(<"$d/numbers.json")"
  # by its number, <site><tenant, 3 digits><nn> (model.py); then as the model has it
  while IFS=$'\t' read -r name vmid at n; do
    [[ -n "$name" ]] || continue
    if [[ -z "$n" ]]; then VM[$name]="$vmid" ADDRESS[$name]="$at"
    else
      printf -v "VM[$name]" '%d%03d%02d' "$vmid" "$at" "$n"
      ADDRESS[$name]="10.$vmid.$at.$((10 + n))"
    fi
  done < <(N="$numbers" yq -p=json -oy -r '(((.cidr // "..") | split(".")) as $c | .number as $t | (strenv(N) | from_json // {}) | to_entries | .[]
      | .key + "\t" + ($c[1] | tostring) + "\t" + ($t | tostring) + "\t" + (.value | tostring)),
    (.instances | to_entries | .[] | .key + "\t" + (.value.vm_id | tostring) + "\t" + (.value.address | sub("/.*", "")))' <<< "$MODEL")
}

# MODEL as what an apply that begins makes, with the disks as they were before it.
# Usage: ctm_model_try <model.json>
ctm_model_try() {
  local was="{}" said
  if [[ -s "$1" ]]; then
    was="$(yq -p=json -o=json -I=0 '.applied // (.instances | with_entries(.value = .value.disk))' "$1")" || return
  fi
  said="$(W="$was" yq -p=json -o=json -I=0 '.applied = (strenv(W) | from_json)' <<< "$MODEL")" || return
  printf '%s\n' "$said" > "$1"
}

# The same, MODEL as it was
ctm_made_beside() { local model="$MODEL"; ctm_made; MODEL="$model"; }

# What the files, as REQUEST has them, say of an instance at SITE: running, stopped, removed (not
# there). Usage: ctm_wanted <name>
ctm_wanted() {
  S="$SITE" N="$1" yq -p=json -oy -r '(.sites[strenv(S)].instances // {}) as $i | ($i | has(strenv(N))) as $h
    | $i[strenv(N)].state // "running" | select($h) // "removed"' <<< "$REQUEST"
}

# A value of the model. Usage: ctm_m <yq path>
ctm_m() { yq -p=json -oy -r "$1" <<< "$MODEL"; }

# pve.py, its findings into FOUND (thing TAB ok|failed TAB detail); its status, 0 when all are ok.
# Usage: ctm_pve <what> [<things a plan makes, by commas> [<VM IDs ctm made, by commas> [<more of the request, JSON>]]]
ctm_pve() {
  local what="$1" rc=0 err
  err="$(mktemp)"
  FOUND="$(M="$MODEL" T="$TOKEN_FILE" C="${2:-}" MADE="${3:-}" MORE="${4:-"{}"}" yq -n -o=json -I=0 '(strenv(M) | from_json) as $m | {"endpoint": $m.endpoint,
      "insecure": $m.insecure, "token_file": strenv(T), "model": $m, "made": (strenv(MADE) | split(",") | map(select(. != "") | to_number)),
      "create": (strenv(C) | split(",") | map(select(. != "")))} * (strenv(MORE) | from_json)' \
    | ctm_py pve "$what" 2>"$err")" || rc=$?
  if (( rc > 1 )); then
    rc="$(tail -n 1 "$err")"; rm -f "$err"
    anfs_die "the cluster could not be asked: $rc"
  fi
  rm -f "$err"
  return "$rc"
}

# The tenant's lock at its site, held to the end of the run. Usage: ctm_lock [<tenths of a second to wait>]
ctm_lock() { ctm_lock_dir "$(ctm_state_dir)" "$REF at $SITE" "${1:-20}"; }

# Usage: ctm_lock_dir <directory> <what is worked on> <tenths of a second>
ctm_lock_dir() {
  mkdir -p "$1"
  anfs_lock "$1/lock" "$3" || cli_field_err --exit 75 tenant locked "another ctm works on $2 ($_ANFS_LOCK_WHY)"
  _CTM_LOCKS+=("$1/lock")
  anfs_on_exit ctm_end
}

ctm_unlock() {
  local l
  for l in "${_CTM_LOCKS[@]}"; do anfs_unlock "$l"; done
  _CTM_LOCKS=()
}

# From here on what ctm says goes through a reader that takes it all, whether or not the caller
# still listens: writing to one that has gone would end ctm in the middle of an apply
ctm_outlive() {
  [[ ! -t 1 ]] || return 0
  trap '' HUP
  local one=false
  [[ ! /dev/fd/1 -ef /dev/fd/2 ]] || one=true
  exec > >(cat || true; cat > /dev/null)
  _CTM_READERS+=($!)
  if $one; then exec 2>&1
  elif [[ ! -t 2 ]]; then
    exec 2> >(cat >&2 || true; cat > /dev/null)
    _CTM_READERS+=($!)
  fi
  anfs_on_exit ctm_end
}

# At the end of the run: the locks let go of, the readers done
ctm_end() {
  ctm_unlock
  (( ${#_CTM_READERS[@]} > 0 )) || return 0
  exec >&- 2>&-
  wait "${_CTM_READERS[@]}" || true
}
_CTM_LOCKS=() _CTM_READERS=()

# The tenant's number, written down for good: it is not given to another
ctm_number_keep() {
  local f="$ANFS_CTM_STATE_HOME/numbers" n
  n="$(ctm_m .number)"
  grep -qxF "$n $REF" "$f" 2>/dev/null || printf '%s %s\n' "$n" "$REF" >> "$f"
}

# Usage: ctm_record <ok|failed|applying> <fingerprint>
ctm_record() { anfs_write_atomic "$(ctm_state_dir)/record" "$1 $EPOCHSECONDS $2 $$"$'\n' 0600; }

# The files say now what was done at once, by ctm instance down or up, or what no apply is needed
# for: a last apply that was ok stays so. Usage: ctm_record_keep <the fingerprint before>
ctm_record_keep() {
  local f s at fp rest
  f="$(ctm_state_dir)/record"
  [[ -f "$f" ]] || return 0
  read -r s at fp rest < "$f"
  [[ "$s" != ok || "$fp" != "$1" ]] || anfs_write_atomic "$f" "ok $at $(ctm_fp) $rest"$'\n' 0600
}

# STATUS of the tenant at SITE, into REPLY, by the records alone
ctm_status() {
  local d s="" at fp pid
  d="$(ctm_state_dir)"
  [[ ! -f "$d/record" ]] || read -r s at fp pid < "$d/record"
  case "$s" in
    "") REPLY=pending ;;
    ok) if [[ "$fp" == "$(ctm_fp)" ]]; then REPLY=ok; else REPLY=changed; fi ;;
    # one that was killed says no more than that it was applying
    applying) if grep -qs ctm "/proc/$pid/cmdline"; then REPLY=applying; else REPLY=failed; fi ;;
    *) REPLY=failed ;;
  esac
  # a change of its public addresses that was not confirmed; one that is on its way is another's to end
  if [[ "$REPLY" != applying && -f "$d/public.pending" ]] && read -r pid < "$d/public.pending" && ! grep -qs ctm "/proc/$pid/cmdline"; then REPLY=failed; fi
}

# What a plan is made from, as 16 characters: the files, the model (so the offer), the state
ctm_inputs() {
  { ctm_fp; printf '%s\n' "$MODEL"; cat "$(ctm_state_dir)/terraform.tfstate" 2>/dev/null || true; } | sha256sum | cut -c1-16
}

# --plan's id is not the plan there is now. Usage: ctm_stale <what changed>
ctm_stale() {
  cli_field_err --exit 75 plan stale "$REF at $SITE: refused: $1 changed since plan ${CLI_OPT[plan]}; nothing is done (ctm plan $REF makes another)"
}

# What the operator adds to the site's network.yml: the leg, from the model.
# Usage: ctm_leg_say [<key> <value>]...   (more for the JSON's result)
ctm_leg_say() {
  local leg
  leg="$(ctm_m .leg)"
  if anfs_json_lines; then anfs_result tenant "$REF" site "$SITE" "$@" leg "$leg"; return 0; fi
  ! anfs_quiet || return 0
  cat <<LEG

The way out is the site's router's: until it has this leg, $TENANT's instances reach only each
other. In $SITE's network.yml (cim's), one more line under the router entry's legs:

  legs:
    - $leg

then: cim network plan router --site $SITE; cim network apply router --site $SITE
(cim rebuilds the router for it, one member at a time: with one member, every tenant's traffic
stops meanwhile)

LEG
}
