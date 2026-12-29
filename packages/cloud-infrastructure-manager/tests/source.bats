#!/usr/bin/env bats
# cim's shell as written, read for mistakes a mechanical sweep leaves (78422b94). Reads files
# only: no cim run, so it runs on macOS too.

setup() {
  SH="$(cd "$BATS_TEST_DIRNAME/../home/.local/lib/anfs/tools/cim/sh" && pwd -P)"
  BIN="$(cd "$BATS_TEST_DIRNAME/../home/.local/bin" && pwd -P)/cim"
}

# ""${a[@]}"" is ${a[@]} unquoted between two empty strings: every element split into words
# (the empty-array guard's sweep, 2aeafdc, left it in cim_plan_cluster: a plan line a word each)
@test "no array expansion is quoted as \"\"\${a[@]}\"\": its elements stay whole" {
  run grep -rnE '""\$\{[A-Za-z_][A-Za-z0-9_]*\[[@*]\]\}""' "$SH" "$BIN"
  [ "$status" -eq 1 ] || { echo "$output"; false; }
}

# site create checks --storage and --block through ${!key}: the names it builds are the ones it sets
@test "site create's CIDR checks name the variables it sets (_S_STORAGE, _S_BLOCK)" {
  local f="$SH/cmd/site.sh" opt key
  key="$(sed -n 's/^ *key="\(.*\)\${opt^^}"$/\1/p' "$f")"
  [ -n "$key" ]
  for opt in storage block; do
    grep -qE "(^| )${key}${opt^^}=" "$f" || { echo "${key}${opt^^} is never set"; false; }
  done
}
