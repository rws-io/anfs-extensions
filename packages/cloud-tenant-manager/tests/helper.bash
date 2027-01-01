# Shared by ctm's tests (load helper): a temp HOME with every XDG directory in it, a stand-in
# cluster (fake-pve.py), stand-ins for cim and mise on PATH, two tenants' files.
# anfs's libraries: ANFS_TEST_LIB's (a core checkout's distro/lib/anfs), else the installed ones.

unset ANFS_JOB _ANFS_JOB_SAID
SECRET=11111111-2222-3333-4444-555555555555

ctm_setup() {
  [[ "$(uname)" == Linux ]] || skip "ctm runs on Linux alone (tests/linux/run)"
  PKG="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  CTM="$PKG/home/.local/bin/ctm"
  local lib="${ANFS_TEST_LIB:-${ANFS_LIB:-}}"
  [[ -f "$lib/bash.sh" && -f "$lib/table.sh" ]] || skip "anfs's libraries: set ANFS_TEST_LIB"
  lib=$(cd -P "$lib" && pwd -P)
  T=$(cd -P "$BATS_TEST_TMPDIR" && pwd -P)
  unset "${!ANFS_CTM_@}" "${!ANFS_@}" NO_COLOR CLICOLOR CLICOLOR_FORCE FORCE_COLOR
  export HOME="$T/home"
  export XDG_CONFIG_HOME="$HOME/.config" XDG_DATA_HOME="$HOME/.local/share"
  export XDG_STATE_HOME="$HOME/.local/state" XDG_CACHE_HOME="$HOME/.cache" XDG_RUNTIME_DIR="$T/run"
  export ANFS_LIB="$lib" ANFS_EVENT_LOG=off COLUMNS=80
  mkdir -p "$XDG_CONFIG_HOME/anfs/tools/ctm" "$T/bin" "$T/run"
  ln -s "$PKG/home/.config/anfs/tools/ctm/ctm.env" "$XDG_CONFIG_HOME/anfs/tools/ctm/ctm.env"
  STATE="$XDG_STATE_HOME/anfs/tools/ctm"
  export ANFS_CTM_TENANTS_DIR="$T/infra/tenants"
  mkdir -p "$ANFS_CTM_TENANTS_DIR"
  # the cluster: cim's router, which ctm's token does not see
  export FAKE_PVE_STATE="$T/pve.json" FAKE_TOFU_LOG="$T/tofu.log" FAKE_OFFER="$T/offer.json"
  cat > "$FAKE_PVE_STATE" <<'J'
{"pools": {"ctm": "cim"}, "vnets": {}, "running": {}, "vms": {"1041": {"node": "pve1", "pool": null, "status": "running", "disk": 20, "config": {"name": "router1"}}}}
J
  : > "$T/calls"; : > "$FAKE_TOFU_LOG"
  openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=127.0.0.1 -keyout "$T/key.pem" -out "$T/cert.pem" 2>/dev/null
  python3 "$PKG/tests/fake-pve.py" "$FAKE_PVE_STATE" "$T/calls" "$T/cert.pem" "$T/key.pem" "$T/port" 3>&- >"$T/pve.log" 2>&1 &
  PVE_PID=$!
  local i
  for i in $(seq 100); do [[ ! -s "$T/port" ]] || break; sleep 0.05; done
  (umask 077; printf 'ctm@pve!ctm=%s\n' "$SECRET" > "$T/ctm-api-token")
  cat > "$FAKE_OFFER" <<J
{"site": "lab", "ok": true,
 "api": {"endpoint": "https://127.0.0.1:$(cat "$T/port")/", "insecure": true, "ok": true},
 "account": {"token_id": "ctm@pve!ctm", "token_file": "$T/ctm-api-token", "pool": "ctm", "ok": true},
 "zone": {"id": "tenants", "type": "vxlan", "nodes": ["pve1", "pve2", "pve3"], "ok": true},
 "range": {"cidr": "10.43.0.0/16", "ok": true}, "mtu": {"bytes": 1450, "ok": true},
 "cpu": {"type": "x86-64-v2-AES", "ok": true},
 "images": {"storage": "nas-images", "ok": true, "images": [
   {"name": "debian-13-20261101", "volid": "nas-images:import/debian-13-20261101.qcow2"},
   {"name": "debian-13-20261217", "volid": "nas-images:import/debian-13-20261217.qcow2"}]},
 "storage": {"id": "local-zfs", "ok": true}, "vxlan": {"port": 4789, "ok": true},
 "front_door": {"offered": false, "ok": false, "why": "cim has no front door yet"},
 "buckets": {"offered": false, "ok": false, "why": "the site's NAS has no buckets"}}
J
  cat > "$T/bin/cim" <<'S'
#!/usr/bin/env bash
echo "$*" >> "${FAKE_OFFER%/*}/cim.log"
[[ "$*" != "network address "* ]] || exec python3 "$FAKE_CIM_PY" "${@:3}"
[[ "$*" != "cluster image "* ]] || exec python3 "${FAKE_CIM_PY%/*}/fake-cim-image.py" "${@:3}"
[[ "$*" == "cluster offer --site "* ]] || { echo "cim: not asked by ctm: $*" >&2; exit 64; }
if [[ "$*" =~ " --only "(api|images)$ && -e "${FAKE_OFFER%/*}/cim-old" ]]; then echo "cim: ${*: -2}: not an item" >&2; exit 64; fi
if [[ "$*" =~ " --only "(api|buckets|images)$ ]]; then
  # as cim: the others are not asked, and nothing is ok but this
  K="${*: -1}" yq -p=json -o=json 'with_entries(select(.key != "site" and .key != strenv(K)) |= (.value = {"asked": false, "ok": false, "why": "not asked"}))
    | (select(strenv(K) == "api") | .api) += (load(strenv(FAKE_OFFER)) | .account | pick(["token_id", "token_file"])) | .only = strenv(K) | .ok = false' "$FAKE_OFFER"
else cat "$FAKE_OFFER"
fi
S
  export FAKE_CIM_PY="$PKG/tests/fake-cim.py" FAKE_CIM_DIR="$T/cim" FAKE_ORDER="$T/order"
  mkdir -p "$FAKE_CIM_DIR"; : > "$FAKE_ORDER"
  cat > "$T/bin/mise" <<S
#!/usr/bin/env bash
# mise x opentofu@<v> -- tofu ...
[[ "\$1" == x && "\$2" == opentofu@* && "\$3" == -- ]] || { echo "mise: \$*" >&2; exit 64; }
shift 4
exec python3 "$PKG/tests/fake-tofu.py" "\$@"
S
  chmod +x "$T/bin/cim" "$T/bin/mise"
  export PATH="$T/bin:$PATH"
}

ctm_teardown() { [[ -z "${PVE_PID:-}" ]] || kill "$PVE_PID" 2>/dev/null || true; }

# A tenant at the lab. Usage: tenant <name> <number> [<instances, YAML>] [<quota, YAML>]
tenant() {
  local d="$ANFS_CTM_TENANTS_DIR/lab/$1"
  mkdir -p "$d"
  cat > "$d/tenant.yml" <<Y
name: $1
number: $2
sites: [lab]
quota: ${4:-{instances: 2, cores: 2, memory: 1G, disk: 20G\}}
ssh_keys: ["ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGV4YW1wbGVleGFtcGxlZXhhbXBsZWV4YW1wbGVleGFt op"]
Y
  printf 'instances: %s\n' "${3:-{web1: {image: debian-13, cores: 1, memory: 512M, disk: 10G\}\}}" > "$d/lab.yml"
}

# The site has a public block, .160 to .163 dynamic, .164 to .167 static; its router a leg for each
# tenant named. Usage: public_site [<name>=<number>...]
public_site() {
  local l legs=""
  for l in "$@"; do legs+="${legs:+, }{\"name\": \"${l%=*}\", \"bridge\": \"t43${l#*=}\", \"cidr\": \"10.43.${l#*=}.0/24\", \"vip\": 1, \"first\": 2}"; done
  cat > "$FAKE_CIM_DIR/site.json" <<J
{"site": "lab", "block": "172.31.1.160/29", "host": "", "pools": {"dynamic": "172.31.1.160/30", "static": "172.31.1.164/30"},
 "lan": "10.40.101.0/24", "storage": "", "supernet": "10.43.0.0/16", "routing": [40, 49], "exposed": [], "hosts": {}, "routers": ["router"],
 "entry": {"kind": "router", "members": {"router1": {}, "router2": {}}, "legs": [$legs]}}
J
}
# What the routers let in now, a line an address: <public> <private> <open, by commas>
router() { cat "$FAKE_CIM_DIR/router" 2>/dev/null || true; }
# cim's addresses, those that are not free: <address> <owner> <name> <to>
held() { yq -p=json -oy -r '.addresses // {} | to_entries | .[] | .key + " " + .value.owner + " " + .value.name + " " + (.value.to // "-")' "$FAKE_CIM_DIR/public.json" 2>/dev/null | sort; }
# At no moment did a router send to an instance that was not there: made after, gone before
order_ok() {
  python3 - "$FAKE_ORDER" <<'PYTHON'
import sys
there, last = set(), set()
for n, l in enumerate(open(sys.argv[1]), 1):
    what, *more = l.split()
    if what == "made":
        there.add(more[0])
    elif what == "gone":
        there.discard(more[0])
    else:
        last = set(more)
    if last - there:
        sys.exit(f"line {n}: {l.strip()}: open to {last - there}, which is not there:\n" + open(sys.argv[1]).read())
PYTHON
}

offer() { yq -i -p=json -o=json "$1" "$FAKE_OFFER"; }
pve() { yq -p=json -oy -r "$1" "$FAKE_PVE_STATE"; }
pve_set() { yq -i -p=json -o=json "$1" "$FAKE_PVE_STATE"; }

# ctm on a terminal of its own, <answer> typed. Usage: typed <answer> <args...>
typed() {
  local answer="$1" line
  shift
  printf -v line '%q ' "$CTM" "$@"
  run bash -c 'printf "%s\n" "$1" | script -qec "$2" /dev/null' _ "$answer" "$line"
}

# The token's secret is nowhere but in its own file: not on the terminal, a log, a plan, a state
no_secret() {
  [[ "$output" != *"$SECRET"* ]]
  local found
  found="$(grep -rl -- "$SECRET" "$HOME" "$T/infra" "$FAKE_TOFU_LOG" 2>/dev/null || true)"
  [[ -z "$found" ]] || { echo "the secret is in: $found"; return 1; }
}

# A value of a line of JSON Lines: the first line that has it. Usage: jl <yq path>
jl() {
  local l v
  while IFS= read -r l; do
    [[ "$l" == '{'* ]] || continue
    v="$(yq -p=json -oy -r "$1 // \"\"" <<< "$l" 2>/dev/null)" || continue
    [[ -z "$v" ]] || { printf '%s\n' "$v"; return 0; }
  done <<< "$output"
  return 1
}

# Until <command> succeeds, 60 seconds at most
until_ok() {
  local i
  for i in {1..600}; do ! "$@" 2>/dev/null || return 0; sleep 0.1; done
  echo "never: $*"
  return 1
}

# The real anfs, ctm installed and opened to it as ppm would (ppm itself a stand-in)
rpc_setup() {
  local kernel d="$T/distro" bin="$HOME/.local/bin" track="$XDG_STATE_HOME/anfs/tools/ppm/installed/rws"
  kernel="$(cd -P "$ANFS_LIB/../../.." && pwd)"
  [[ -x "$kernel/distro/bin/anfs" ]] || skip "anfs itself: set ANFS_TEST_LIB to a core checkout's distro/lib/anfs"
  mkdir -p "$bin" "$track" "$d/bin" "$d/lib" "$HOME/.local/lib"
  ln -s "$kernel/distro/lib/anfs" "$d/lib/anfs"
  ln -s "$kernel/distro/lib/ppm" "$d/lib/ppm"
  ln -s "$kernel/distro/bin/anfs" "$d/bin/anfs"
  ln -s "$kernel/distro/bin/anfs" "$bin/anfs"
  ln -s "$CTM" "$bin/ctm"
  cat > "$d/bin/ppm" <<S
#!/usr/bin/env bash
case "\$*" in
  "list --meta rpc --json") yq -o=json '[{"package": "rws/cloud-tenant-manager", "status": "installed", "value": (.meta.rpc | tostring)}]' "$PKG/package.yml" ;;
  *) echo "[]" ;;
esac
S
  chmod +x "$d/bin/ppm"
  printf 'files:\n  - ".local/bin/ctm"\n' > "$track/cloud-tenant-manager.yml"
  printf 'organizations: {}\n' > "$XDG_CONFIG_HOME/anfs/machine.yml"
  export ANFS_LIB="$d/lib/anfs" PATH="$bin:$PATH"
}

# One call over anfs rpc. Usage: rpc <method> [<params, JSON>] [read]
rpc() {
  run --separate-stderr anfs rpc --grant "${3:-write}" <<< "{\"jsonrpc\": \"2.0\", \"id\": 1, \"method\": \"$1\", \"params\": ${2:-{\}}}"
  echo "$1: $output"
}
