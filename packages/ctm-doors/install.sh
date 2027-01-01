# ctm-doors
#
# post_install: a user service (lib/anfs/service.sh) for each ~/.config/anfs/tools/ctm-doors/<door>.conf, which are the
# host's own and never shipped: ctm-doors-<door>.service, listening on
# ~/.local/state/anfs/tools/ctm-doors/doors/<door>.sock. Installed again (ppm install rws/ctm-doors), it takes a
# file that is new, changed or gone. post_remove takes the services away; the files and keys stay.

_ctm_doors_pkg() {
  # shellcheck source=/dev/null
  source "$_ANFS_LIB_DIR/paths.sh"
  # shellcheck source=/dev/null
  source "$_ANFS_LIB_DIR/service.sh"
  anfs_tool_paths ctm-doors
  CTM_DOORS="$ANFS_CTM_DOORS_STATE_HOME/doors"
}

_ctm_doors_spec() {
  # shellcheck disable=SC2034 # service.sh's, by name
  declare -gA CTM_DOORS_SVC=([label]="io.rws.ctm-doors-$1" [unit]="ctm-doors-$1.service" [by]=rws/ctm-doors
    [desc]="ctm's door '$1', on another host, as a socket here" [log]="$ANFS_CTM_DOORS_STATE_HOME/$1.log")
}

# Those there is a service for
_ctm_doors_installed() {
  local f
  for f in "$ANFS_SVC_UNIT_DIR"/ctm-doors-*.service; do
    [[ -e "$f" ]] || continue
    f="${f##*/ctm-doors-}"
    printf '%s\n' "${f%.service}"
  done
}

post_install() {
  _ctm_doors_pkg
  local conf name had run n=0
  # where ppm linked it: the home or the package root
  run="$(anfs_lib_dir ctm-doors)/door"
  [[ -x "$run" ]] || { ppm_fail "no $run"; return; }
  # the directory first: a container mounts it, whether or not a door is there yet
  mkdir -p -m 0700 "$CTM_DOORS"
  while IFS= read -r had; do
    [[ -e "$ANFS_CTM_DOORS_CONFIG_HOME/$had.conf" ]] && continue
    _ctm_doors_spec "$had"
    anfs_service_remove CTM_DOORS_SVC
    rm -f -- "$CTM_DOORS/$had.sock"
    user_message "the door '$had' has no $had.conf any more: closed"
  done < <(_ctm_doors_installed)
  for conf in "$ANFS_CTM_DOORS_CONFIG_HOME"/*.conf; do
    [[ -e "$conf" ]] || continue
    name="${conf##*/}"
    name="${name%.conf}"
    [[ "$name" =~ ^[a-z][a-z0-9-]{0,30}$ ]] || { ppm_fail "$name.conf: a door's name is small letters, digits and -"; return; }
    _ctm_doors_spec "$name"
    anfs_service_write CTM_DOORS_SVC "$run" listen "$conf" "$CTM_DOORS/$name.sock" &&
      anfs_service_load CTM_DOORS_SVC || { ppm_fail "the door '$name' is not open: journalctl --user -u ctm-doors-$name"; return; }
    n=$((n + 1))
  done
  if (( n )); then user_message "ctm's doors here: $n, in $(anfs_display "$CTM_DOORS")"
  else user_message "no door yet: write $(anfs_display "$ANFS_CTM_DOORS_CONFIG_HOME")/<door>.conf (this package's README), then ppm install rws/ctm-doors"; fi
}

post_remove() {
  _ctm_doors_pkg
  local name
  while IFS= read -r name; do
    _ctm_doors_spec "$name"
    anfs_service_remove CTM_DOORS_SVC
    rm -f -- "$CTM_DOORS/$name.sock"
  done < <(_ctm_doors_installed)
  rmdir "$CTM_DOORS" 2>/dev/null || true
}
