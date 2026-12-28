# cim: the paths, and cim's settings. Sourced by cim.sh; functions only.
#
#   ANFS_CIM_SITES_DIR  ~/.config/anfs/tools/cim/sites unless set: the sites, what the person declares (each a
#                  repo of its own), so CONFIG in core's XDG rule, like pmm's machines/
#   CIM_STATE_DIR  ~/.local/state/anfs/tools/cim: per site, what cim records (sites/<site>/: discovered.yml,
#                  entries/, ssh/, logs/runs/, logs/hosts/, media/, tofu/)
#   CIM_DATA_DIR   ~/.local/share/anfs/tools/cim: per site, the key (sites/<site>/ssh/); beside sites/, the
#                  toolchain (venv/, collections/, plugins/)
#   CIM_CACHE_DIR  ~/.cache/anfs/tools/cim: per site, what a plan makes (sites/<site>/: logs/runs/, the run
#                  directories it plans in, tofu/ and runs/, with the plan apply uses, tfplan;
#                  what its check runs found, cluster/), so a plan changes nothing in the state;
#                  safe to remove (apply plans again)
#   _CIM_RUNTIME    the sites' agents (sites/<site>/): $_CIM_RUNTIME_DIR, else $XDG_RUNTIME_DIR/cim (Linux, when it
#                  is a directory: per user, memory only), else /tmp/cim-<uid> (macOS: a socket
#                  path is capped at 104 bytes). Under bats the live one is refused when an agent
#                  is used (cim_agent_paths): a test must never reach the operator's agents.

# The live runtime directories, the ones a test must never use: one per line
# shellcheck disable=SC2034 # its globals are the library's and the commands' (cim.sh)
cim_runtime_live() {
  printf '%s\n' "/tmp/cim-$(id -u)"
  [[ -z "${XDG_RUNTIME_DIR:-}" ]] || printf '%s\n' "${XDG_RUNTIME_DIR%/}/cim"
}

# cim's settings and the paths. The settings are read for any tool that sources the library
# (ctm): the environment, else ~/.config/anfs/tools/cim/cim.local.env, else cim.env (anfs_conf_value), else
# the default. _CIM_CONF_FILLED names those read here from a file. Safe to call again.
cim_paths() {
  local name
  for name in ANFS_CIM_SITES_DIR ANFS_CIM_SITE ANFS_CIM_AGENT_LIFETIME ANFS_CIM_PYTHON ANFS_CIM_UV_VERSION; do
    [[ -z "${!name:-}" ]] || continue
    if declare -F anfs_conf_value >/dev/null && anfs_conf_value cim "$name"; then
      printf -v "$name" '%s' "$REPLY"
      [[ " ${_CIM_CONF_FILLED:-} " == *" $name "* ]] || _CIM_CONF_FILLED+=" $name"
    else
      printf -v "$name" '%s' ""
    fi
  done
  # the sites: declared by the person (CONFIG); _CIM_SITES_DEFAULT says the default is in use
  # (kept from an earlier call: by then ANFS_CIM_SITES_DIR is set)
  : "${_CIM_SITES_DEFAULT:=false}"
  if [[ -z "$ANFS_CIM_SITES_DIR" ]]; then
    ANFS_CIM_SITES_DIR="${ANFS_CIM_CONFIG_HOME:-${XDG_CONFIG_HOME:-$HOME/.config}/anfs/tools/cim}/sites"
    _CIM_SITES_DEFAULT=true
  fi
  [[ -n "$ANFS_CIM_AGENT_LIFETIME" ]] || ANFS_CIM_AGENT_LIFETIME=8h
  [[ -n "$ANFS_CIM_PYTHON" ]] || ANFS_CIM_PYTHON=3.13
  [[ -n "$ANFS_CIM_UV_VERSION" ]] || ANFS_CIM_UV_VERSION=0.13.8
  CIM_STATE_DIR="${ANFS_CIM_STATE_HOME:-${XDG_STATE_HOME:-$HOME/.local/state}/anfs/tools/cim}"
  CIM_DATA_DIR="${ANFS_CIM_DATA_HOME:-${XDG_DATA_HOME:-$HOME/.local/share}/anfs/tools/cim}"
  CIM_CACHE_DIR="${ANFS_CIM_CACHE_HOME:-${XDG_CACHE_HOME:-$HOME/.cache}/anfs/tools/cim}"
  _CIM_RUNTIME="${_CIM_RUNTIME_DIR:-}"
  if [[ -z "$_CIM_RUNTIME" ]]; then
    if [[ "$(uname -s)" == Linux && -n "${XDG_RUNTIME_DIR:-}" && -d "$XDG_RUNTIME_DIR" ]]; then
      _CIM_RUNTIME="${XDG_RUNTIME_DIR%/}/cim"
    else
      _CIM_RUNTIME="/tmp/cim-$(id -u)"
    fi
  fi
  _CIM_RUNTIME="${_CIM_RUNTIME%/}"
  # The toolchain, whatever the site: the Ansible venv and collections, the providers' cache
  _CIM_VENV="$CIM_DATA_DIR/venv"
  CIM_COLLECTIONS="$CIM_DATA_DIR/collections"
  CIM_PLUGINS="$CIM_DATA_DIR/plugins"
  # uv, pinned, run through mise (a core anfs component): nothing global is set on the machine
  CIM_UV=(mise x "uv@$ANFS_CIM_UV_VERSION" -- uv)
}

# Under a test, stop when <dir> is a live runtime directory (the operator's agents)
cim_runtime_guard() {
  local live
  [[ -n "${BATS_TEST_TMPDIR:-}" ]] || return 0
  while IFS= read -r live; do
    [[ "${1%/}" != "$live" ]] || anfs_die "refusing $live under a test: set _CIM_RUNTIME_DIR to a directory of the test's"
  done < <(cim_runtime_live)
}
