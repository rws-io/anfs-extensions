# cim's part in a nested lab's boot and shutdown (rws-833w): `cim __lab up|down <step>`, which the
# units of roles/nested_lab run as the account cim runs as, in the site's directory. Not in cim's help.
# Sourced by bin/cim only; functions only.
#
#   network       up: the host has its address in the lab (libvirt starts the network by itself)
#   services      pcm's services that need that address alone (DNS, telemetry)
#   nas           the NAS's machine; up: until it serves NFS
#   mounts        up: the host's mounts of it (down is the unit's own, as root: cim-lab-unmount)
#   machines      the other machines; down: all at once, so no node waits for a quorum that is gone
#   nas-services  pcm's services with files on a mount (OpenBao's snapshots); then podman's own restarts
#   end           up: what failed, in one place, and 1 if anything did
#
# A step that fails still ends with 0: systemd ends every process of a unit whose start failed, and
# the machines are such processes. What failed is in $_CIM_LAB_RUN/<step>.failed (/run/cim-lab), a step
# that ended has <step>.ended, and `end` and `cim host test` read them. Every wait has a limit.

# The limits, in seconds
_cim_lab_limits() {
  : "${_CIM_LAB_RUN:=/run/cim-lab}" "${_CIM_LAB_NETWORK_WAIT:=120}" "${_CIM_LAB_NAS_WAIT:=300}"
  : "${_CIM_LAB_MOUNT_WAIT:=45}" "${_CIM_LAB_MACHINE_WAIT:=300}" "${_CIM_LAB_SERVICE_WAIT:=300}"
  # pmm's own: 60 s for the guest's poweroff over ssh, 30 for ACPI, then qemu's quit and a kill
  : "${_CIM_LAB_MACHINE_STOP:=110}" "${_CIM_LAB_SERVICE_STOP:=45}"
  : "${_CIM_LAB_SSH_PORT:=22}"
}

cmd___lab() {
  local way="${1:-}" step="${2:-}" start=$SECONDS
  case "$way:$step" in
    up:network|up:services|up:nas|up:mounts|up:machines|up:nas-services|up:end) ;;
    down:services|down:nas|down:machines|down:nas-services) ;;
    *) cli_usage_err "__lab up|down <step>: the units of roles/nested_lab run it" ;;
  esac
  _cim_lab_limits
  cim_require_yq
  # shellcheck disable=SC2119
  cim_site
  CIM_LAB_STEP="$step"
  if [[ "$way" == down ]]; then
    "_cim_lab_down_${step//-/_}" || true
    echo "down in $((SECONDS - start)) s"
    return 0
  fi
  mkdir -p "$_CIM_LAB_RUN"
  if [[ "$step" == end ]]; then _cim_lab_up_end; return; fi
  # whether this is a second try (systemctl reload): then a service that runs is looked at again too
  CIM_LAB_AGAIN=false
  [[ ! -s "$_CIM_LAB_RUN/$step.failed" ]] || CIM_LAB_AGAIN=true
  rm -f "${_CIM_LAB_RUN:?}/${step:?}.failed" "${_CIM_LAB_RUN:?}/${step:?}.ended"
  "_cim_lab_up_${step//-/_}" || _cim_lab_failed "it stopped early"
  : > "$_CIM_LAB_RUN/$step.ended"
  if [[ -s "$_CIM_LAB_RUN/$step.failed" ]]; then echo "ended in $((SECONDS - start)) s, not all of it up"
  else echo "up in $((SECONDS - start)) s"
  fi
}

# Say what failed, and keep it
_cim_lab_failed() {
  echo "failed: $*" >&2
  printf '%s\n' "$*" >> "$_CIM_LAB_RUN/$CIM_LAB_STEP.failed"
}

# Run <command> until it passes, <seconds> at the most
_cim_lab_until() {
  local end=$((SECONDS + $1))
  shift
  while ! "$@"; do
    (( SECONDS < end )) || return 1
    sleep 1
  done
}

# True when the host has an address in <cidr>, or the address itself
_cim_lab_here() { [[ -n "$(ip -4 -o addr show to "$1" 2>/dev/null)" ]]; }

# True when <address> takes a connection on <port>
# shellcheck disable=SC2016 # the inner bash's own $1
_cim_lab_answers() { timeout -k 1 3 bash -c ': < "/dev/tcp/$1/$2"' _ "$1" "$2" 2>/dev/null; }

# True when an NFS mount is at <path>, by the kernel's table: never looks into it
_cim_lab_mounted() { findmnt -rn -t nfs,nfs4 --mountpoint "$1" >/dev/null 2>&1; }

_cim_lab_up_network() {
  local nets net server
  cim_site_vars
  nets="$SITE_LAN"
  # the storage network too, when the NAS is mounted over it
  while IFS="$ANFS_US" read -r _ server; do
    [[ -n "$SITE_STORAGE" && " $nets " != *" $SITE_STORAGE "* ]] || continue
    ! cim_cidr_contains "$server" "$SITE_STORAGE" || nets+=" $SITE_STORAGE"
  done < <(cim_lab_mounts)
  for net in $nets; do
    _cim_lab_until "$_CIM_LAB_NETWORK_WAIT" _cim_lab_here "$net" ||
      _cim_lab_failed "the host has no address in the lab's $net after $_CIM_LAB_NETWORK_WAIT s: pmm network list"
  done
}

# --- the machines -------------------------------------------------------------------------------

# The site's machines of <kind> (nas, node) to take <up|down>, as rows (the file, the name, its address). One that is
# defined and not made yet is not a boot's to make
_cim_lab_pmm() {
  local kind="$1" want="$2" file name k last="" states="" st address
  while IFS="$ANFS_US" read -r file name address k; do
    [[ "$k" == "$kind" ]] || continue
    if [[ "$file" != "$last" ]]; then
      last="$file"
      states="$(timeout -k 5 60 pmm -f "$file" list --json < /dev/null | yq -p=json -oy -r '.[] | select(.name | test("/")) | (.name | split("/") | .[-1]) + " " + .status')" ||
        { echo "pmm could not list the machines of $(anfs_display "$file")" >&2; states=""; }
    fi
    st="$(awk -v n="$name" '$1 == n { $1 = ""; sub(/^ /, ""); print; exit }' <<< "$states")"
    case "$want:$st" in
      up:defined|down:defined|down:stopped) ;;
      # no word of it: pmm did not answer, and its own up or down says why
      *) anfs_row "$file" "$name" "$address" ;;
    esac
  done < <(cim_lab_machines)
}

# Start each machine of <kind>: one pmm a machine, so that one that does not come up does not
# keep the next down (but those it is a depends_on: of)
_cim_lab_machines_up() {
  local file name address limit
  # a machine's depends_on: are started by the same pmm, each with its own wait for ssh
  limit=$((_CIM_LAB_MACHINE_WAIT * 2 + 60))
  while IFS="$ANFS_US" read -r -u 7 file name address; do
    [[ -n "$name" ]] || continue
    if ! ANFS_PMM_SSH_TIMEOUT="$_CIM_LAB_MACHINE_WAIT" timeout -k 10 "$limit" pmm -f "$file" up "$name" < /dev/null 7<&-; then
      _cim_lab_failed "the machine $name did not come up: pmm -f $(anfs_display "$file") logs $name"
    elif [[ "$1" == node ]] && ! _cim_lab_until 30 _cim_lab_answers "$address" "$_CIM_LAB_SSH_PORT"; then
      _cim_lab_failed "pmm says the machine $name is up, and $address does not answer on ssh"
    fi
  done 7< <(_cim_lab_pmm "$1" up)
}

# Stop each machine of <kind>, all at once
_cim_lab_machines_down() {
  local file name pid
  local -A pids=()
  while IFS="$ANFS_US" read -r -u 7 file name _; do
    [[ -n "$name" ]] || continue
    timeout -k 5 "$_CIM_LAB_MACHINE_STOP" pmm -f "$file" down "$name" < /dev/null 7<&- &
    pids[$!]="$name"
  done 7< <(_cim_lab_pmm "$1" down)
  for pid in "${!pids[@]}"; do
    wait "$pid" || echo "failed: the machine ${pids[$pid]} was not stopped cleanly" >&2
  done
}

_cim_lab_up_nas() {
  local server said=" "
  _cim_lab_machines_up nas
  while IFS="$ANFS_US" read -r _ server; do
    [[ -n "$server" && "$said" != *" $server "* ]] || continue
    said+="$server "
    _cim_lab_until "$_CIM_LAB_NAS_WAIT" _cim_lab_answers "$server" 2049 ||
      _cim_lab_failed "the NAS does not serve NFS at $server after $_CIM_LAB_NAS_WAIT s"
  done < <(cim_lab_mounts)
}
_cim_lab_down_nas() { _cim_lab_machines_down nas; }
_cim_lab_up_machines() { _cim_lab_machines_up node; }
_cim_lab_down_machines() { _cim_lab_machines_down node; }

# --- the mounts ---------------------------------------------------------------------------------

_cim_lab_up_mounts() {
  local path server
  while IFS="$ANFS_US" read -r path server; do
    [[ -n "$path" ]] || continue
    # looked into, so its automount mounts it; never while nobody would answer
    if _cim_lab_answers "$server" 2049; then timeout -k 5 "$_CIM_LAB_MOUNT_WAIT" ls -d "$path/." >/dev/null || true; fi
    _cim_lab_mounted "$path" || _cim_lab_failed "$path is not mounted from $server"
  done < <(cim_lab_mounts)
}

# --- the services -------------------------------------------------------------------------------

# How <name>'s containers are, podman's words for them; nothing when none runs
_cim_lab_pcm_status() {
  timeout -k 5 30 pcm ps "$1" --json < /dev/null 2>/dev/null | yq -p=json -oy -r '.[] | .status' 2>/dev/null || true
}
_cim_lab_pcm_well() {
  local s
  s="$(_cim_lab_pcm_status "$1")"
  [[ -n "$s" ]] && ! grep -qE '\((starting|unhealthy)\)' <<< "$s"
}

# Start the services that have files on a mount of the NAS (<true>), or those that have none (<false>)
_cim_lab_services_up() {
  local name listen mounts m missing on_nas
  while IFS="$ANFS_US" read -r -u 7 name listen mounts; do
    on_nas=false
    [[ -z "$mounts" ]] || on_nas=true
    [[ -n "$name" && "$1" == "$on_nas" ]] || continue
    # cim host apply starts the units of a lab that runs already: nothing of it is made again
    if ! $CIM_LAB_AGAIN && _cim_lab_pcm_well "$name"; then echo "$name runs"; continue; fi
    missing=""
    _cim_lab_until 5 _cim_lab_here "$listen" || missing="the host does not have its address, $listen"
    for m in $mounts; do _cim_lab_mounted "$m" || missing="$m is not mounted"; done
    if [[ -n "$missing" ]]; then
      _cim_lab_failed "$name was not started: $missing"
      # its containers of before a crash: podman's own restart would start them, and hang on the mount
      timeout -k 5 "$_CIM_LAB_SERVICE_STOP" pcm down -f "$name" < /dev/null 7<&- >/dev/null 2>&1 || true
      continue
    fi
    if ! timeout -k 10 "$_CIM_LAB_SERVICE_WAIT" pcm up "$name" < /dev/null 7<&-; then
      _cim_lab_failed "pcm up $name failed: journalctl -u cim-lab-$CIM_LAB_STEP"
    elif ! _cim_lab_until "$_CIM_LAB_SERVICE_WAIT" _cim_lab_pcm_well "$name"; then
      _cim_lab_failed "$name runs and is not well: pcm logs $name"
    fi
  done 7< <(cim_lab_services)
}

_cim_lab_services_down() {
  local name mounts i on_nas
  local -a names=()
  while IFS="$ANFS_US" read -r name _ mounts; do
    on_nas=false
    [[ -z "$mounts" ]] || on_nas=true
    [[ -n "$name" && "$1" == "$on_nas" ]] || continue
    [[ -z "$(_cim_lab_pcm_status "$name")" ]] || names+=("$name")
  done < <(cim_lab_services)
  for ((i = ${#names[@]} - 1; i >= 0; i--)); do
    timeout -k 5 "$_CIM_LAB_SERVICE_STOP" pcm down -f "${names[i]}" < /dev/null ||
      echo "failed: ${names[i]} was not stopped cleanly" >&2
  done
}

_cim_lab_up_services() { _cim_lab_services_up false; }
_cim_lab_down_services() { _cim_lab_services_down false; }
_cim_lab_down_nas_services() { _cim_lab_services_down true; }
_cim_lab_up_nas_services() {
  _cim_lab_services_up true
  # podman's restart of the account's `always` containers waited for this (its drop-in): what is not
  # cim's comes back now
  : > "$_CIM_LAB_RUN/services"
  [[ "$(systemctl --user is-enabled podman-restart.service 2>/dev/null)" != enabled ]] ||
    systemctl --user --no-block start podman-restart.service || true
}

# --- the end ------------------------------------------------------------------------------------

_cim_lab_up_end() {
  local step rc=0 line said=""
  for step in network services nas mounts machines nas-services; do
    if [[ ! -e "$_CIM_LAB_RUN/$step.ended" ]]; then
      rc=1 said+="$step: it did not end: journalctl -b -u cim-lab-$step"$'\n'
    elif [[ -s "$_CIM_LAB_RUN/$step.failed" ]]; then
      rc=1
      while IFS= read -r line; do said+="$step: $line"$'\n'; done < "$_CIM_LAB_RUN/$step.failed"
    fi
  done
  (( rc )) || said=$'the lab is up\n'
  printf '%s' "$said" | tee "$_CIM_LAB_RUN/end"
  return "$rc"
}
