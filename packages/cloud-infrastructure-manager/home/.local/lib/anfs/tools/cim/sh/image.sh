# cim: the images tenants save of their VMs (cluster.yml's tenants: {own_images: true}), which ctm asks for:
# a VM's disk, cleaned, on the images' storage as ctm.<owner>.<name>.qcow2. All of it is done by root on
# the VM's node, by image-node.py, sent there over ssh as the automation account. What goes with it is a VM's ID and
# names, each of a strict form, here and there: no path, no volume, no option. Sourced by cim.sh;
# functions only.

# A node's word for how it ended, as an exit status. Usage: cim_image_exit <code>
cim_image_exit() {
  case "$1" in
    invalid) echo 64 ;;
    unknown | taken | refused | unclean) echo 65 ;;
    unavailable) echo 69 ;;
    locked | busy | exhausted | unresponsive) echo 75 ;;
    *) echo 1 ;;
  esac
}

# image-node.py on a member, as root: its answer, one line of JSON, into REPLY. False when the
# member gave none. Usage: cim_image_on <member> <command> [<argument>...]
cim_image_on() {
  local ip user cmd
  ip="$(HOST="$1" cim_yq '.all.hosts[strenv(HOST)].target_ip' "$SITE_INV/hosts.yml")"
  user="$(cim_yq .automation_user "$SITE_INV/group_vars/all.yml")"
  printf -v cmd '%q ' sudo -n python3 -I -c \
    "import sys; s = sys.stdin.read(); exec(compile(s, 'image-node', 'exec'), {'__name__': '__main__', 'SRC': s})" "${@:2}"
  # shellcheck disable=SC2086 # _CIM_SSH_OPTS is words
  REPLY="$(ssh $_CIM_SSH_OPTS "${user:-ansible}@$ip" "${cmd% }" < "$ANFS_CIM_LIB_HOME/sh/image-node.py" | tail -n 1)" || true
  [[ "$REPLY" == '{"ok": '* ]]
}

# The same on the first member that answers
cim_image_any() {
  local m
  while IFS= read -r m; do
    ! cim_image_on "$m" "$@" || return 0
  done < <(cim_cluster_members)
  anfs_fail 69 "no node of $SITE_NAME answered"
}

# A value of an answer. Usage: cim_image_v <answer> <yq path>
cim_image_v() { yq -p=json -oy -r "$2" <<< "$1"; }

# The answer, or the command's end with what it says
cim_image_ok() {
  [[ "$(cim_image_v "$1" .ok)" == true ]] || anfs_fail "$(cim_image_exit "$(cim_image_v "$1" .code)")" "$(cim_image_v "$1" .why)"
}
