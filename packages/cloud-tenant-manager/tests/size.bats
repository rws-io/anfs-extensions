#!/usr/bin/env bats
# An instance's cores, memory and disk changed: the files and what ctm says of
# them, against the stand-ins. What the provider does with it is provider.bats'.

bats_require_minimum_version 1.5.0
load helper
setup() { ctm_setup; F="$ANFS_CTM_TENANTS_DIR/lab/acme/lab.yml"; }
teardown() {
  [[ -z "${DOOR_PID:-}" ]] || kill "$DOOR_PID" 2>/dev/null || true
  ctm_teardown
}

FOUR='{instances: 4, cores: 4, memory: 4G, disk: 40G}'
sized=(--image debian-13 --cores 1 --memory 512M --disk 10G)
go() { run --separate-stderr "$CTM" "$@"; echo "$*: $status: $output$stderr"; }
up() { go instance update acme "$@" --json; }
refused() { [ "$status" -eq "$1" ]; [ "$(yq -p=json -oy '.field + " " + .code' <<< "${stderr_lines[-1]}")" = "$2" ]; }
res() { grep '^{"result"' <<< "$output" | yq -p=json -o=json -I=0 .result; }
web1() { N="${1:-web1}" yq -o=json -I=0 '.instances[strenv(N)]' "$F"; }

@test "instance update: what is named is changed, all else in the file as it was; nothing asked of a cluster" {
  tenant acme 1 '{}' "$FOUR"
  cat > "$F" <<'Y'
# acme's
networks: {default: {}} # one
instances:
  # the first
  web1: {image: debian-13, cores: 1, memory: 512M, disk: 10G} # keep
  db1:
    image: debian-13-20261101
    cores: 1 # few
    memory: 1G
    disk: 5G
Y
  chmod 644 "$F"; cp "$F" "$T/was"
  up web1 --cores 2 --disk 20G
  [ "$status" -eq 0 ]
  [ "$(res)" = '{"tenant":"lab/acme","site":"lab","name":"web1","cores":2,"memory":"512M","disk":"20G","changed":true,"made":false}' ]
  up db1 --memory 1536M
  [ "$status" -eq 0 ]
  cat "$F"
  sed 's/cores: 1, memory: 512M, disk: 10G/cores: 2, memory: 512M, disk: 20G/; s/memory: 1G$/memory: 1536M/' "$T/was" | cmp - "$F"
  [ "$(stat -c %a "$F")" = 644 ]
  # so already
  cp "$F" "$T/was"
  up web1 --cores 2 --memory 512M
  [ "$status" -eq 0 ]
  [ "$(res | yq -p=json '.changed')" = false ]
  cmp "$F" "$T/was"
  # one not made yet is what it is made as, a smaller disk too
  up web1 --disk 5G
  [ "$status" -eq 0 ]
  [ "$(web1)" = '{"image":"debian-13","cores":2,"memory":"512M","disk":"5G"}' ]
  [ ! -s "$T/cim.log" ]; [ ! -s "$FAKE_TOFU_LOG" ]; [ ! -s "$T/calls" ]
}

@test "instance update: what is wrong names its field, and nothing is written" {
  tenant acme 1 '{web1: {image: debian-13, cores: 1, memory: 512M, disk: 10G}, web2: {image: debian-13, cores: 1, memory: 512M, disk: 10G}}' '{instances: 2, cores: 3, memory: 2G, disk: 30G}'
  cp "$F" "$T/was"
  up web1; refused 64 "cores required"
  up web1 --cores 0; refused 64 "cores invalid"
  up web1 --cores=; refused 64 "cores invalid"
  up web1 --cores 1.5; refused 64 "cores invalid"
  up web1 --memory 2; refused 64 "memory invalid"
  up web1 --memory=; refused 64 "memory invalid"
  up web1 --memory 128M; refused 64 "memory invalid"
  up web1 --disk 1G; refused 64 "disk invalid"
  up web1 --disk 10M; refused 64 "disk invalid"
  # over the quota, by its numbers
  up web1 --cores 3; refused 64 "cores invalid"
  [[ "$stderr" == *"over the quota at lab: cores: 4 asked for by 2 instances, the quota is 3"* ]]
  up web1 --cores 2 --memory 2G --disk 10G; refused 64 "memory invalid"
  up web1 --disk 21G; refused 64 "disk invalid"
  up nope --cores 2; refused 1 "name unknown"
  up web1 --cores 2 --site sin; refused 1 "site unknown"
  cmp "$F" "$T/was"
  # files over their quota are put right by it, not made worse, and no other's fault is this option's
  yq -i '.quota.cores = 1' "$ANFS_CTM_TENANTS_DIR/lab/acme/tenant.yml"
  up web1 --disk 11G
  [ "$status" -eq 1 ]; [[ "${stderr_lines[-1]}" == "ctm: over the quota at lab: cores: 2 asked for"* ]]
  cmp "$F" "$T/was"
  yq -i '.quota.cores = 3 | .quota.memory = "768M"' "$ANFS_CTM_TENANTS_DIR/lab/acme/tenant.yml"
  up web1 --memory 256M; [ "$status" -eq 0 ]
  # out of the file, and there until an apply
  "$CTM" -q apply acme -y
  "$CTM" -q instance remove acme web1
  up web1 --cores 2; refused 1 "name removed"
}

@test "instance update: a disk is no smaller than the last apply made it; before an apply the old is taken back" {
  tenant acme 1 '{web1: {image: debian-13, cores: 1, memory: 512M, disk: 10G}}' "$FOUR"
  "$CTM" -q apply acme -y
  cp "$F" "$T/was"
  up web1 --disk 9G; refused 64 "disk invalid"
  [[ "$stderr" == *"9G is less than the 10G it has"* ]]
  up web1 --cores 2 --disk 30G; [ "$status" -eq 0 ]
  [ "$(res | yq -p=json '.made')" = true ]
  [[ "$output" == *"cuts web1's power and starts it again"* ]]
  go list --json; [[ "$output" == *changed* ]]
  # smaller than the file's, and not than the disk
  up web1 --disk 20G; [ "$status" -eq 0 ]
  up web1 --disk 9G; refused 64 "disk invalid"
  up web1 --cores 1 --disk 10G; [ "$status" -eq 0 ]
  cmp "$F" "$T/was"
  go show acme --json; [ "$(yq -p=json .status <<< "$output")" = ok ]
  up web1 --disk 20G; [[ "$output" == *"its filesystem grows at its next start"* ]]
  "$CTM" -q apply acme -y
  up web1 --disk 19G; refused 64 "disk invalid"
  # an apply that failed: the disk is held to what the last good one made, and the plan to what is there
  up web1 --disk 25G; [ "$status" -eq 0 ]
  FAKE_TOFU_FAIL=apply go apply acme -y; [ "$status" -eq 1 ]
  up web1 --disk 19G; refused 64 "disk invalid"
  FAKE_TOFU_FAIL=apply go apply acme -y; [ "$status" -eq 1 ]
  up web1 --disk 20G; [ "$status" -eq 0 ]
  go plan acme; [ "$status" -eq 0 ]; [[ "$output" == *"no change"* ]]
  go apply acme -y; [ "$status" -eq 0 ]
  [ "$(yq -p=json 'has("applied")' "$STATE/sites/lab/lab/acme/model.json")" = false ]
}

@test "instance update: the plan's row is an update; it is applied by its id; the other's is no row" {
  tenant acme 1 '{web1: {image: debian-13, cores: 1, memory: 512M, disk: 10G}, web2: {image: debian-13, cores: 1, memory: 512M, disk: 10G}}' "$FOUR"
  "$CTM" -q apply acme -y
  up web1 --cores 2 --memory 1G --disk 20G
  go plan acme --json
  [ "$(jl .result.changes)" = 1 ]
  [ "$(grep '^{"item":"instance web1"' <<< "$output" | yq -p=json -oy '.status + " " + (.detail | contains("it restarts") | tostring)')" = "plan true" ] || [[ "$output" == *'instance web1'*update*'it restarts'* ]]
  id="$(jl .result.plan)"
  go apply acme --plan "$id" -y; [ "$status" -eq 0 ]
  go test acme; [ "$status" -eq 0 ]
}

@test "plan: an instance that would be made again for its size, or a disk that shrinks, is refused, and not applied" {
  tenant acme 1 '{web1: {image: debian-13, cores: 1, memory: 512M, disk: 10G}}' "$FOUR"
  "$CTM" -q apply acme -y
  cp "$FAKE_PVE_STATE" "$T/was"
  "$CTM" -q instance update acme web1 --cores 2
  local c
  for c in "plan acme" "apply acme -y"; do
    # shellcheck disable=SC2086
    FAKE_TOFU_REBUILD=1 go $c --json
    [ "$status" -eq 1 ]
    [[ "${stderr_lines[-1]}" == *"refused: instance web1: it would be made again, what is on its disk lost, and its image is the same; nothing is changed"* ]]
  done
  run ! grep -q ' apply .*tfplan' <(tail -n 6 "$FAKE_TOFU_LOG")
  cmp "$FAKE_PVE_STATE" "$T/was"
  [ -z "$(find "$HOME" -name tfplan)" ]
  # by hand, in the file
  "$CTM" -q instance update acme web1 --cores 1
  sed -i 's/disk: 10G/disk: 5G/' "$F"
  go apply acme -y
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"instance web1: its disk has 10G and its file says 5G"* ]]
  cmp "$FAKE_PVE_STATE" "$T/was"
  # another image is asked for by its name
  sed -i 's/disk: 5G/disk: 10G/; s/image: debian-13/image: debian-13-20261101/' "$F"
  go plan acme; [ "$status" -eq 0 ]
  [[ "$output" == *"rebuilt, what is on its disk is lost"* ]]
}
