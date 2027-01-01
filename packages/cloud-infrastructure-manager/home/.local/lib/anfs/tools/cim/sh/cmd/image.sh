# cim cluster image: a tenant's VM saved as an image of its own, and that image removed
# (sh/image.sh). Sourced by bin/cim only (not cim.sh); functions only.

# The site keeps tenants' images, its agent runs, and the names have their form. Into STORAGE.
# Usage: cim_image_ready <owner> <name>
cim_image_ready() {
  cim_require_yq
  cim_site
  cim_cluster_problem
  [[ -z "$REPLY" ]] || anfs_die_next "$(cim_validate_site_cmd)" "$(anfs_display "$SITE_CLUSTER"): $REPLY"
  [[ "$(cim_yq '.tenants.own_images' "$SITE_CLUSTER")" == true ]] \
    || anfs_fail 69 "$SITE_NAME keeps no images of its tenants': $(anfs_display "$SITE_CLUSTER")'s tenants does not say own_images: true"
  [[ "$1" =~ ^[a-z]([a-z0-9-]{0,18}[a-z0-9])?$ ]] || cli_usage_err "that is not a tenant's name"
  [[ "$2" =~ ^[a-z]([a-z0-9-]{0,38}[a-z0-9])?$ ]] || cli_usage_err "that is not an image's name: 1 to 40 lower-case letters, digits and dashes, a letter first"
  STORAGE="$(cim_yq '.tenants.images' "$SITE_CLUSTER")"
  cim_agent_start
}

cmd_cluster_image_create() {
  local vm="${CLI_OPT[vm]:-}" STORAGE node a
  [[ -n "$vm" ]] || cli_usage_err "say the VM: --vm VMID"
  [[ "$vm" =~ ^[1-9][0-9]{2,8}$ ]] || cli_usage_err "that is not a VM's ID"
  cim_image_ready "$1" "$2"
  cim_image_any where "$vm" "$1"
  cim_image_ok "$REPLY"
  node="$(cim_image_v "$REPLY" .node)"
  cim_image_on "$node" create "$vm" "$1" "$2" "$STORAGE" \
    || anfs_fail 1 "$node did not say how it ended: cim cluster offer says whether the image is there"
  a="$REPLY"
  cim_image_ok "$a"
  anfs_item "$2" created "$1's, of VM $vm on $node: $(( $(cim_image_v "$a" .disk) >> 30 )) GiB disk, $(( $(cim_image_v "$a" .size) >> 20 )) MiB kept, the VM was off for $(cim_image_v "$a" '.seconds.down') s"
}

cmd_cluster_image_remove() {
  local STORAGE
  cim_image_ready "$1" "$2"
  cim_image_any remove "$1" "$2" "$STORAGE"
  cim_image_ok "$REPLY"
  anfs_item "$2" removed "$1's, $(( $(cim_image_v "$REPLY" .size) >> 20 )) MiB"
}
