# cim: a site that is a nested lab, its nodes and its NAS machines of pmm's on the backplane itself,
# so that a reboot of that machine is the whole site's (rws-833w). Nothing declares it: the site's
# directory has a pmm project (pmm/<project>/pmm.yml) with a machine at the address of a host in
# hosts.yml or of a truenas entry in services.yml. A site without one (metal, a backplane) has no lab.
#
# The hosts layer (roles/nested_lab) makes systemd units of it on the backplane; each runs one step,
# `cim __lab up|down <step>` (cmd/lab.sh), which reads the site's files as they are then: a machine or a
# service added since is in the next boot with no apply. Sourced by cim.sh; functions only.

# The backplane a lab can be on: the machine cim runs on, a Debian one. Into REPLY; "" for none
cim_lab_host() {
  REPLY="$(cim_yq '[(.all.hosts // {}) | to_entries | .[] | select(.value.role == "backplane" and .value.os == "debian")] | .[0].key' "$SITE_INV/hosts.yml")"
}

# The addresses the site's NASes are at (each truenas entry's storage_address, and its address, a
# host's name made its target_ip), one per line
cim_lab_nas_addresses() {
  [[ -f "$SITE_SERVICES" ]] || return 0
  HOSTS="$SITE_INV/hosts.yml" yq -r '(load(strenv(HOSTS)).all.hosts // {}) as $h
    | (. // {}) | to_entries | .[] | select(.value | tag == "!!map") | select(.value.kind == "truenas") | .value
    | ((.address // "") | tostring) as $a | (.storage_address // "", $h[$a].target_ip // $a)
    | select(. != "")' "$SITE_SERVICES" 2>/dev/null || true
}

# The site's machines that are pmm's here, as rows: the pmm.yml, the machine, its address, nas or
# node; in each file's order. Nothing when the site is not a lab
cim_lab_machines() {
  local f name addrs a nas all kind
  cim_lab_host
  [[ -n "$REPLY" ]] || return 0
  nas="$(cim_lab_nas_addresses)"
  all="$nas"$'\n'"$(cim_yq_rows '(.all.hosts // {}) | .[] | select(.role != "backplane") | .target_ip // ""' "$SITE_INV/hosts.yml" 2>/dev/null || true)"
  for f in "$SITE_DIR"/pmm/*/pmm.yml; do
    [[ -f "$f" ]] || continue
    while IFS="$ANFS_US" read -r name addrs; do
      for a in $addrs; do
        grep -qxF -- "$a" <<< "$all" || continue
        kind=node
        ! grep -qxF -- "$a" <<< "$nas" || kind=nas
        anfs_row "$f" "$name" "$a" "$kind"
        break
      done
    done < <(cim_yq_rows '(.machines // {}) | to_entries | .[] | .key + strenv(US)
      + ([(.value.networks // {}) | select(tag == "!!map") | .[] | select(tag == "!!map") | .ipv4_address // ""] | join(" "))' "$f" 2>/dev/null)
  done
}

# The lab host's mounts of a NAS that is one of those machines, as rows: the mount point, the
# server. Not one whose NAS cim has not applied yet: the hosts layer has not mounted it either
cim_lab_mounts() {
  local mounts n host
  cim_lab_host
  host="$REPLY"
  [[ -n "$host" ]] || return 0
  n="$(cim_lab_machines | awk -F "$ANFS_US" '$4 == "nas"' | grep -c . || true)"
  [[ "$n" -gt 0 ]] || return 0
  mounts="$(H="$host" yq -o=json -I=0 '.all.hosts[strenv(H)].nfs_mounts // {}' "$SITE_INV/hosts.yml" 2>/dev/null)" || mounts='{}'
  M="$mounts" cim_yq_rows -p=json '. as $s | strenv(M) | from_json | to_entries | .[] | .key as $p | ($s[.value] // {})
    | select(has("server") and (has("waiting") | not)) | $p + strenv(US) + .server' <<< "$(cim_nfs_shares_json)"
}

# The services cim has applied on the lab host, as rows: pcm's name, the address it listens on, the
# mounts of the NAS it uses (spaces between). A pcm-<name> kind is pcm's <name>; pcm-netboot has the site's
# dnsmasq beside it. An entry never applied has no settings yet: starting it is its apply's
cim_lab_services() {
  local host entry kind on listen target name paths m all_mounts
  local -a names
  local -A said=()
  cim_lab_host
  host="$REPLY"
  [[ -n "$host" && -f "$SITE_SERVICES" ]] || return 0
  target="$(H="$host" cim_yq '.all.hosts[strenv(H)].target_ip' "$SITE_INV/hosts.yml")"
  all_mounts="$(cim_lab_mounts | cut -d "$ANFS_US" -f1)"
  while IFS="$ANFS_US" read -r entry kind on listen; do
    [[ "$on" == "$host" ]] || continue
    cim_record_get services "$entry" applied
    [[ -n "$REPLY" ]] || continue
    paths=""
    while IFS= read -r m; do
      [[ -n "$m" ]] || continue
      ! E="$entry" M="$m" yq -e '[.[strenv(E)] | .. | select(tag == "!!str") | select((. + "/") | test("^" + strenv(M) + "/"))] | length > 0' \
        "$SITE_SERVICES" >/dev/null 2>&1 || paths+="${paths:+ }$m"
    done <<< "$all_mounts"
    names=("${kind#pcm-}")
    [[ "$kind" != pcm-netboot ]] || names=(dnsmasq netboot)
    for name in "${names[@]}"; do
      [[ -z "${said[$name]:-}" ]] || continue
      said[$name]=1
      anfs_row "$name" "${listen:-$target}" "$paths"
    done
  done < <(cim_yq_rows '(. // {}) | to_entries | .[] | select(.value | tag == "!!map") | select((.value.kind // "") | test("^pcm-"))
    | [.key, .value.kind, .value.host // "", .value.listen // ""] | join(strenv(US))' "$SITE_SERVICES" 2>/dev/null)
}

# What the hosts layer makes units from, as JSON: {} when the site is no lab, else {host, mounts}
cim_lab_json() {
  local rows host
  rows="$(cim_lab_machines)"
  [[ -n "$rows" ]] || { echo '{}'; return 0; }
  cim_lab_host
  host="$REPLY"
  H="$host" M="$(cim_lab_mounts | cut -d "$ANFS_US" -f1)" yq -n -o=json -I=0 \
    '{"host": strenv(H), "mounts": (strenv(M) | split("\n") | map(select(. != "")))}'
}

# The lab's part of a host's fingerprint: "-" for every host but a lab's
cim_lab_host_fp() {
  local json
  json="$(cim_lab_json)"
  [[ "$(H="$1" yq -p=json -oy '.host == strenv(H)' <<< "$json")" == true ]] || json=-
  printf '%s\n' "$json"
}

# Write it for a play ({"cim_lab": ...}, ansible-playbook -e @<file>) and print its path
cim_lab_vars() {
  local d f
  d="$(cim_scratch)" f="$d/lab.json"
  mkdir -p "$d"
  cim_lab_json | yq -p=json -o=json -I=2 '{"cim_lab": .}' > "$f.new"
  mv "$f.new" "$f"
  printf '%s\n' "$f"
}
