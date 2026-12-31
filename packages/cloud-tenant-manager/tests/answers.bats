#!/usr/bin/env bats
# An apply, up and restart are done when the instance answers: when its console asks for a login. With a
# limit, after which it is said and nothing has failed.

bats_require_minimum_version 1.5.0
load helper
setup() {
  ctm_setup
  export _CTM_ANSWER_WAIT=2
  tenant acme 1 '{web1: {image: debian-13, cores: 1, memory: 512M, disk: 10G}}' '{instances: 4, cores: 8, memory: 8G, disk: 80G}'
  F="$ANFS_CTM_TENANTS_DIR/lab/acme/lab.yml"
}
teardown() { ctm_teardown; }

go() { run --separate-stderr "$CTM" "$@"; echo "$*: $status: $output$stderr"; }
ok() { go "$@"; [ "$status" -eq 0 ]; }
res() { grep '^{"result"' <<< "$output" | yq -p=json -o=json -I=0 ".result${1:-}"; }
opened() { grep -c '^WS .* open$' "$T/calls" || true; }

@test "answers: an apply ends once the new instance asks for a login; one asked for before is seen too" {
  _CTM_ANSWER_WAIT=20
  pve_set '.console = "late"'
  local at="$EPOCHSECONDS"
  ok apply acme -y --json
  (( EPOCHSECONDS - at >= 1 && EPOCHSECONDS - at < 15 ))
  [ "$(res .not_answering)" = "[]" ]
  [ "$(opened)" = 1 ]
  [[ "$output$stderr" != *"not answering yet"* ]]
  pve_set '.console = "asked"'
  ok instance restart acme web1 --json
  [ "$(res .answers)" = true ]
  # Enter is all that was typed
  ok instance restart acme web1
  no_secret
}

@test "answers: one that does not is made all the same: said, no failure, all of it recorded" {
  pve_set '.console = "silent"'
  ok apply acme -y --json
  [ "$(res .not_answering)" = '["web1"]' ]
  [[ "$output$stderr" == *"web1 is made, not answering yet: no login is asked for yet, after 2 s"* ]]
  ok list --json; [ "$(yq -p=json '.[0].status' <<< "$output")" = ok ]
  ok plan acme; [[ "$output" == *"no change"* ]]
  ok instance restart acme web1 --json; [ "$(res '.answers')" = false ]
  ok instance down acme web1 --json; [ "$(res '.answers')" = null ]
  ok instance up acme web1 --json; [ "$(res '.answers')" = false ]
  # up already: not looked at
  : > "$T/calls"
  ok instance up acme web1 --json; [ "$(res '.answers')" = null ]
  [ "$(opened)" = 0 ]
}

@test "answers: what does not restart is not waited for, nor one without an ssh key" {
  ok apply acme -y
  pve_set '.console = "silent"'
  : > "$T/calls"
  # a disk alone, and nothing at all
  ok instance update acme web1 --disk 12G; ok apply acme -y --json; [ "$(res .not_answering)" = "[]" ]
  [ "$(opened)" = 0 ]
  # cores: it restarts
  ok instance update acme web1 --cores 2; ok apply acme -y --json; [ "$(res .not_answering)" = '["web1"]' ]
  : > "$T/calls"
  # a login at the console alone
  local hash; hash="\$6\$saltsalt\$$(printf 'a%.0s' {1..86})"
  go instance create acme web2 --image debian-13 --cores 1 --memory 512M --disk 10G --console-user rob --console-password-hash - <<< "$hash"
  [ "$status" -eq 0 ]
  ok apply acme -y --json; [ "$(res .not_answering)" = "[]" ]
  ok instance restart acme web2 --json; [ "$(res .answers)" = null ]
  [ "$(opened)" = 0 ]
}

@test "answers: several at once wait side by side; a site that lets ctm open no console is no failure" {
  local i
  for i in 2 3 4; do ok instance create acme "web$i" --image debian-13 --cores 1 --memory 512M --disk 10G --tenant-keys; done
  pve_set '.console = "silent"'
  _CTM_ANSWER_WAIT=6
  local at="$EPOCHSECONDS"
  ok apply acme -y --json
  [ "$(res .not_answering)" = '["web1","web2","web3","web4"]' ]
  (( EPOCHSECONDS - at < 20 ))
  pve_set '.console = "none"'
  ok instance restart acme web1 --json
  [ "$(res .answers)" = null ]
  [[ "$output$stderr" == *"could not be looked at"* ]]
}
