# ctm: a tenant's run directory, and OpenTofu. Made again before every run:
#
#   main.tf                   the provider, a local backend, the module (modules/tenant)
#   tenant.auto.tfvars.json   the model (tenant.sh)
#   backend.hcl               the state's path: the tenant's state directory, wherever tofu runs
#
# A plan runs in the cache ($ANFS_CTM_CACHE_HOME/sites/<site>/<env>/<tenant>/), an apply in the
# state directory. The token is PROXMOX_VE_API_TOKEN in tofu's environment alone, read from the file
# cim's offer names; what tofu prints goes to the run's log, the token and the hashes of console
# passwords masked. Those are in the tfvars, the plan and the state, which are the operator's alone
# to read (0600). Functions only.

# The pins, cim's own: OpenTofu, run through mise, and the provider (tests/ctm.bats compares them)
CTM_PIN_TOFU=1.13.9
CTM_PIN_PROXMOX=0.123.1

ctm_main_tf() {
  cat <<TF
# Made by ctm $_CTM_VERSION for $REF at $SITE: remade on every run, never edited.

terraform {
  required_version = ">= 1.10"
  required_providers {
    proxmox = { source = "bpg/proxmox", version = "$CTM_PIN_PROXMOX" }
  }
  backend "local" {}
}

variable "endpoint" { type = string }
variable "insecure" { type = bool }
variable "tenant" { type = any }
variable "console" {
  type      = map(string)
  sensitive = true
}

# The API alone, with ctm's own token (PROXMOX_VE_API_TOKEN): no ssh to any node
provider "proxmox" {
  endpoint = var.endpoint
  insecure = var.insecure
}

module "tenant" {
  source  = "$1"
  tenant  = var.tenant
  console = var.console
}
TF
}

# The run directory in <root>, into WD (MODEL first)
ctm_render() {
  WD="$1/sites/$SITE/$REF"
  mkdir -p "$WD" "$(ctm_state_dir)"
  ctm_main_tf "$(realpath -m --relative-to="$(realpath -m "$WD")" "$(realpath "$ANFS_CTM_LIB_HOME/modules/tenant")")" > "$WD/main.tf"
  printf 'path = "%s/terraform.tfstate"\n' "$(ctm_state_dir)" > "$WD/backend.hcl"
  yq -p=json -o=json '(.console // {}) as $c | del(.console) | {"endpoint": .endpoint, "insecure": .insecure, "tenant": ., "console": $c}' <<< "$MODEL" > "$WD/tenant.auto.tfvars.json"
  rm -f "$WD/tfplan"
}

# tofu in WD, its output in the run's log (anfs_run). Usage: ctm_tofu <what> <args...>
ctm_tofu() {
  local what="$1" PROXMOX_VE_API_TOKEN PROXMOX_VE_API_SECRET CONSOLE_PASSWORD_HASH
  shift
  anfs_require mise "https://mise.jdx.dev, which core installs"
  mkdir -p "$ANFS_CTM_CACHE_HOME/plugins"
  IFS= read -r PROXMOX_VE_API_TOKEN < "$TOKEN_FILE" || true
  PROXMOX_VE_API_SECRET="${PROXMOX_VE_API_TOKEN#*=}"
  export PROXMOX_VE_API_TOKEN
  # a line each: those of now, and of what the last apply made
  CONSOLE_PASSWORD_HASH="$(for w in "$MODEL" "$(cat "$(ctm_state_dir)/model.json" 2>/dev/null || true)"; do
    [[ -z "$w" ]] || yq -p=json -oy -r '.console // {} | .[]' <<< "$w"
  done)"
  TF_IN_AUTOMATION=1 TF_PLUGIN_CACHE_DIR="$ANFS_CTM_CACHE_HOME/plugins" \
    anfs_run "$what" -- anfs_run_masked PROXMOX_VE_API_TOKEN PROXMOX_VE_API_SECRET CONSOLE_PASSWORD_HASH -- \
    mise x "opentofu@$CTM_PIN_TOFU" -- tofu -chdir="$WD" "$@"
}

# Why the last tofu of this run failed, in the provider's words, into REPLY ("" when it did not say):
# from the run's log, where the secrets are masked
ctm_why() {
  REPLY="$(awk '/^== tofu [a-z]+: / && !/: exit [0-9]+$/ { t = "" } { t = t $0 "\n" } END { printf "%s", t }' "${_ANFS_RUN_LOG:-/dev/null}" 2>/dev/null \
    | python3 -IB "$ANFS_CTM_LIB_HOME/sh/rows.py" why)" || REPLY=""
}

# The plan made and read: ROWS, a line per change (<thing> TAB <change> TAB <detail>), CREATES,
# the things it makes, and CHANGES, the hash of all it changes. Usage: ctm_plan [-destroy]
ctm_plan() {
  local json
  ctm_tofu "tofu init" init -input=false -no-color -backend-config=backend.hcl \
    || { ctm_why; anfs_die "tofu init failed for $REF at $SITE${REPLY:+: $REPLY}"; }
  ctm_tofu "tofu plan" plan -input=false -no-color -out=tfplan "$@" \
    || { rm -f "$WD/tfplan"; ctm_why; anfs_die "tofu plan failed for $REF at $SITE${REPLY:+: $REPLY}"; }
  json="$(TF_IN_AUTOMATION=1 mise x "opentofu@$CTM_PIN_TOFU" -- tofu -chdir="$WD" show -json tfplan 2>/dev/null)" \
    || anfs_die "the plan does not read (tofu show -json)"
  ctm_own "$json"
  ctm_kept "$json"
  CHANGES="$(yq -p=json -o=json -I=0 '[.resource_changes // [] | .[] | select((.change.actions | join(",")) != "no-op")]' <<< "$json" | sha256sum | cut -c1-16)"
  ROWS="$(python3 -IB "$ANFS_CTM_LIB_HOME/sh/rows.py" <<< "$json")" || anfs_die "the plan does not read (rows.py)"
  CREATES="$(awk -F'\t' '$2 == "create" { printf "%s%s", s, $1; s = "," }' <<< "$ROWS")"
}

# A plan that touches what is not this tenant's is refused, and not kept: ctm's token could apply it.
# The numbers it has had are in ctm's list. Usage: ctm_own <the plan, JSON> [<what it is, if no plan>]
ctm_own() {
  local found had whose thing why rc=0 n what="${2:-the plan}"
  n="$(ctm_m .number)"
  whose="$(awk -v n="$n" '$1 == n { print $2; exit }' "$ANFS_CTM_STATE_HOME/numbers" 2>/dev/null || true)"
  if [[ -n "$whose" && "$whose" != "$REF" ]]; then
    rm -f "${WD:-/nonexistent}/tfplan"
    anfs_die "$REF at $SITE: refused: number $n is $whose's; nothing is changed"
  fi
  had="$(awk -v r="$REF" '$2 == r { printf "%s%s", s, $1; s = "," }' "$ANFS_CTM_STATE_HOME/numbers" 2>/dev/null || true)"
  found="$(python3 -IB "$ANFS_CTM_LIB_HOME/sh/own.py" "${REF#*/}" "$(ctm_m .cidr)" "$n" "$had" <<< "$1")" || rc=$?
  (( rc != 0 )) || return 0
  rm -f "${WD:-/nonexistent}/tfplan"
  # no finding: it did not run to its end, and a plan not checked is not applied
  [[ -n "$found" ]] || anfs_die "whether $what is $REF's alone is not known (own.py)"
  while IFS=$'\t' read -r thing why; do anfs_warn "$thing: not $REF's: $why"; done <<< "$found"
  anfs_die "$REF at $SITE: refused: $what touches what is not the tenant's (above); nothing is changed"
}

# A plan that would lose an instance's disk with nobody having asked for that, or shrink one, is
# refused, and not kept. Usage: ctm_kept <the plan, JSON>
ctm_kept() {
  local found rc=0 thing why
  found="$(python3 -IB "$ANFS_CTM_LIB_HOME/sh/rows.py" lost <<< "$1")" || rc=$?
  (( rc != 0 )) || return 0
  rm -f "$WD/tfplan"
  [[ -n "$found" ]] || anfs_die "whether the plan keeps $REF's disks is not known (rows.py)"
  while IFS=$'\t' read -r thing why; do anfs_warn "$thing: $why"; done <<< "$found"
  IFS=$'\t' read -r thing why <<< "$found"
  anfs_die "$REF at $SITE: refused: $thing: $why; nothing is changed"
}

# ROWS said, each with <status>
ctm_rows() {
  local thing change detail
  local -a things
  mapfile -t things < <(cut -f1 <<< "$ROWS")
  anfs_item_width "${things[@]}"
  while IFS=$'\t' read -r thing change detail; do
    [[ -z "$thing" ]] || anfs_change "$thing" "$change" "$1" "$detail"
  done <<< "$ROWS"
}
