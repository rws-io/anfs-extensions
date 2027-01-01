# cim: what the site gives a tenant operator (cluster.yml's tenants:; ctm): the offer, one JSON
# object (cim cluster offer), and its checks (cim cluster test). offer.py reads the cluster's API
# and says each item's ok; here, what the site declares. Sourced by cim.sh; functions only.

# Whether cluster.yml declares tenants
# shellcheck disable=SC2034 # its globals are the library's and the commands' (cim.sh)
cim_tenants_declared() {
  [[ -f "$SITE_CLUSTER" && "$(yq '.tenants | tag' "$SITE_CLUSTER" 2>/dev/null)" == '!!map' ]]
}

# What is wrong with cluster.yml's tenants, into REPLY ("" when nothing); each key optional:
#   tenants: {zone: tenants, storage: local-zfs, images: nas-images, own_images: true, cpu: x86-64-v2-AES}
cim_cluster_tenants_problem() {
  local t k v r own="" images="" mtu lan all="$SITE_INV/group_vars/all.yml"
  REPLY=""
  t="$(yq '.tenants | tag' "$SITE_CLUSTER")"
  [[ "$t" != '!!null' ]] || return 0
  [[ "$t" == '!!map' ]] || { REPLY="tenants: a map, e.g. tenants: {images: nas-images} (each key optional: zone, storage, images, own_images, cpu)"; return 0; }
  while IFS=$'\t' read -r k v; do
    [[ -n "$k" ]] || continue
    [[ "$k" != images ]] || images="$v"
    case "$k" in
      zone) [[ -z "$v" || "$v" =~ ^[A-Za-z][A-Za-z0-9]{1,7}$ ]] \
              || { REPLY="tenants.zone: $v is not a zone's name: 2 to 8 letters and digits, a letter first"; return 0; } ;;
      storage|images) [[ -z "$v" || "$v" =~ ^[A-Za-z][A-Za-z0-9_.-]*$ ]] \
              || { REPLY="tenants.$k: $v is not a Proxmox storage's name"; return 0; } ;;
      cpu) case "$v" in
             ""|x86-64-v2|x86-64-v2-AES|x86-64-v3|x86-64-v4) ;;
             *) REPLY="tenants.cpu: $v is not x86-64-v2, x86-64-v2-AES, x86-64-v3 or x86-64-v4"; return 0 ;;
           esac ;;
      own_images) own="$v"
        [[ "$v" == true || "$v" == false || -z "$v" ]] || { REPLY="tenants.own_images: $v is not true or false"; return 0; } ;;
      *) REPLY="tenants.$k: not a key cim knows (zone, storage, images, own_images, cpu)"; return 0 ;;
    esac
  # a value that is no word is said by its first line, and refused
  done < <(yq -r '.tenants | to_entries | .[] | .key + "\t" + ((.value // "") | tostring | sub("[\n\t]", " "))' "$SITE_CLUSTER")
  [[ "$own" != true || -n "$images" ]] || { REPLY="tenants.own_images: they are kept on the images' storage, and tenants.images names none"; return 0; }
  IFS=$'\t' read -r mtu lan r < <([[ ! -f "$all" ]] || yq -r '[.tenant_mtu // 1450, .lan_mtu // 1500, .tenant_supernet // ""] | map(tostring) | join("\t")' "$all" 2>/dev/null) || true
  [[ -n "$r" ]] || { REPLY="tenants: the site has no range for them (tenant_supernet in group_vars/all.yml)"; return 0; }
  # its number is in the name of each of their networks, which the nodes' rule goes by (tenants_node.yml)
  { [[ "$r" =~ ^10\.([1-9][0-9]{0,2})\.0\.0/16$ ]] && (( BASH_REMATCH[1] < 256 )); } \
    || { REPLY="tenants: tenant_supernet $r is not 10.<1 to 255>.0.0/16: ctm numbers a site, and names its networks, by the second octet"; return 0; }
  (( ${mtu:-1450} + 50 <= ${lan:-1500} )) \
    || REPLY="tenants: tenant_mtu $mtu does not fit in lan_mtu $lan: VXLAN takes 50 bytes of it"
}

# Where cim keeps ctm's token's secret, which the cluster layer makes (tenants.yml): as its own
# (cim_cluster_token_file), 0600, never printed; the offer names the file
cim_cluster_ctm_token_file() {
  printf '%s\n' "$SITE_STATE/secrets/cluster/ctm-api-token"
}

# The storage for tenants (S3's protocol) that the site's NAS has, as its entry's last apply published it
# (the truenas kind's outputs.json, buckets), and the entry; {} when no truenas entry declares buckets:
cim_offer_buckets_json() {
  local file name out
  file="$(cim_layer_file services)"
  name="$([[ ! -f "$file" ]] || yq -r '[(. // {}) | to_entries | .[] | select(.value | tag == "!!map")
    | select(.value.kind == "truenas" and .value.buckets != null) | .key] | .[0] // ""' "$file" 2>/dev/null)"
  [[ -n "$name" ]] || { echo '{}'; return 0; }
  out="$(cim_entry_dir services "$name")/outputs.json"
  if [[ -f "$out" ]]; then N="$name" yq -p=json -o=json -I=0 '(.buckets // {}) + {"entry": strenv(N)}' "$out"
  else N="$name" yq -n -o=json -I=0 '{"entry": strenv(N)}'
  fi
}

# The DNS server for the tenants' domains, as the site's tenant-dns entry's last apply published it (its outputs.json,
# dns), and the entry; {} when no entry is of that kind
cim_offer_dns_json() {
  local file name out
  file="$(cim_layer_file services)"
  name="$([[ ! -f "$file" ]] || yq -r '[(. // {}) | to_entries | .[] | select(.value | tag == "!!map")
    | select(.value.kind == "tenant-dns") | .key] | .[0] // ""' "$file" 2>/dev/null)"
  [[ -n "$name" ]] || { echo '{}'; return 0; }
  out="$(cim_entry_dir services "$name")/outputs.json"
  if [[ -f "$out" ]]; then N="$name" yq -p=json -o=json -I=0 '(.dns // {}) + {"entry": strenv(N)}' "$out"
  else N="$name" yq -n -o=json -I=0 '{"entry": strenv(N)}'
  fi
}

# offer.py's request, as JSON. Usage: cim_offer_request <vxlan ok: true|false> <why not> [<the one item to ask>]
cim_offer_request() {
  local insecure=true buckets="{}" dns="{}"
  [[ "${3:-buckets}" != buckets ]] || buckets="$(cim_offer_buckets_json)"
  [[ "${3:-dns}" != dns ]] || dns="$(cim_offer_dns_json)"
  [[ "$(yq -r '.proxmox.insecure | tostring' "$SITE_CONF" 2>/dev/null)" == false ]] && insecure=false
  SITE="$SITE_NAME" EP="$(cim_cluster_endpoint)" INSECURE="$insecure" ALL="$SITE_INV/group_vars/all.yml" \
    TOKEN="$(cim_cluster_token_file)" CTM="$(cim_cluster_ctm_token_file)" BUCKETS="$buckets" DNS="$dns" VXOK="$1" VXWHY="$2" ONLY="${3:-}" \
    yq -o=json -I=0 'load(strenv(ALL)) as $all | {
      "site": strenv(SITE), "endpoint": strenv(EP), "insecure": env(INSECURE),
      "members": .members, "token_file": strenv(TOKEN), "ctm_token_file": strenv(CTM),
      "zone": (.tenants.zone // "tenants"), "range": ($all.tenant_supernet // ""), "mtu": ($all.tenant_mtu // 1450),
      "cpu": (.tenants.cpu // "x86-64-v2-AES"), "storage": (.tenants.storage // $all.guest_datastore // "local-zfs"),
      "images": (.tenants.images // ""), "own_images": (.tenants.own_images // false), "lan": ([$all.lan_cidr, $all.storage_cidr] | map(select(. != null))),
      "buckets": (strenv(BUCKETS) | from_json), "dns": (strenv(DNS) | from_json),
      "vxlan": ({"ok": env(VXOK), "why": strenv(VXWHY)} | with_entries(select(.value != ""))),
      "only": strenv(ONLY)
    }' "$SITE_CLUSTER"
}

# offer.py, Python's bytecode kept in cim's cache: a host whose Python has none compiled it at each run.
# Usage: cim_offer_py <offer|test>
cim_offer_py() { python3 -X "pycache_prefix=$CIM_CACHE_DIR/pycache" "$ANFS_CIM_LIB_HOME/sh/offer.py" "$1"; }

# The offer's checks, for cim cluster test, a line each on stderr; 0 when what the cluster layer
# makes is ok. The nodes' VXLAN rule is the play's (tenants_node.yml), run before this.
cim_offer_test() {
  cim_offer_request true "" | cim_offer_py test >&2
}
