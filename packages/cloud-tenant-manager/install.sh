# rws/cloud-tenant-manager. Installing it opens nothing: ctm door up does. post_remove closes the
# door, when it is open, and takes its service away; a reinstall leaves it as it is.

post_remove() {
  ! ${keep_tracker:-false} || return 0
  ANFS_LIB="${_ANFS_LIB_DIR:-${ANFS_LIB:-}}" "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/home/.local/bin/ctm" -q door down
}
