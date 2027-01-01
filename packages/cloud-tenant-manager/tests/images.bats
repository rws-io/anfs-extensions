#!/usr/bin/env bats
# A tenant's own images: whose each is, what is made from one, the quota, and what is passed to cim. cim is a
# stand-in (fake-cim-image.py); what it does on a node has its own tests there.

bats_require_minimum_version 1.5.0
load helper
Q='{instances: 4, cores: 8, memory: 8G, disk: 80G}'
W='{web1: {image: debian-13, cores: 1, memory: 512M, disk: 10G}}'
setup() {
  ctm_setup; rpc_setup
  offer '.images.own = []'
  tenant acme 1 "$W" "$Q"; tenant beta 2 "$W" "$Q"
  export _CTM_ANSWER_WAIT=1
}
teardown() { [[ -z "${DOOR_PID:-}" ]] || kill "$DOOR_PID" 2>/dev/null || true; ctm_teardown; }
go() { run --separate-stderr "$CTM" "$@"; echo "$*: $status: $output$stderr"; }
ok() { go "$@"; [ "$status" -eq 0 ]; }
refused() { [ "$status" -eq "$1" ]; [ "$(yq -p=json -oy '.field + " " + .code' <<< "${stderr_lines[-1]}")" = "$2" ]; }
# Another tenant's, as cim's offer has it
theirs() { N="$2" O="$1" offer '.images.own += [{"owner": strenv(O), "name": strenv(N), "volid": "nas-images:import/ctm." + strenv(O) + "." + strenv(N) + ".qcow2", "disk": 10737418240, "size": 1000, "created": 1798825674}]'; }
asked() { grep -c "^cluster image $1" "$T/cim.log" || true; }
F() { echo "$ANFS_CTM_TENANTS_DIR/lab/$1/lab.yml"; }
model() { echo "$STATE/sites/lab/lab/$1/model.json"; }
made() { "$CTM" apply "$1" -y >/dev/null 2>&1; }

@test "images: saved of an instance that runs; cim is given the tenant, the VM and the name, and nothing else" {
  made acme
  ok image create acme base --instance web1 --json
  [ "$(grep '^{"result"' <<< "$output" | yq -p=json -oy '.result | [.tenant, .site, .name, .instance, .disk, (.size | tostring)] | join(" ")')" = "lab/acme lab base web1 10G 314572800" ]
  grep -qx 'cluster image create acme base --vm 4300101 --site lab' "$T/cim.log"
  ok image list --tenant acme --json
  [ "$(yq -p=json -oy -r '.[] | .kind + " " + .name + " " + (.disk // "-")' <<< "$output")" = "site debian-13-20261101 -"$'\n'"site debian-13-20261217 -"$'\n'"own base 10G" ]
  # the site's list alone is as it was
  ok image list --site lab --json
  [[ "$output" != *base* ]]
  ok image show acme base --json
  [ "$(yq -p=json -o=json -I=0 '[.name, .disk, .instances]' <<< "$output")" = '["base","10G",[]]' ]
  no_secret
}

@test "images: an instance is made from the tenant's own; its disk is no smaller; the image gone, it stays and nothing is to change" {
  made acme
  ok image create acme base --instance web1
  ok instance create acme web2 --image base --cores 1 --memory 512M --disk 9G --tenant-keys
  go plan acme
  [ "$status" -ne 0 ]; [[ "$stderr" == *"instances.web2.disk: 9G is less than base's, 10G"* ]]
  yq -i '.instances.web2.disk = "10G"' "$(F acme)"
  # not made yet: the image is needed
  go image remove acme base --json; refused 1 "name used"
  [ "$(asked remove)" = 0 ]
  made acme
  [ "$(yq -p=json -oy '.instances.web2.image' "$(model acme)")" = "nas-images:import/ctm.acme.base.qcow2" ]
  ok image show acme base --json
  [ "$(yq -p=json -o=json -I=0 .instances <<< "$output")" = '["web2"]' ]
  ok image remove acme base --json
  [ "$(jl .result.state)" = removed ]
  ok plan acme
  [[ "$output" == *"no change"* ]]
  # but another is not made from it
  ok instance create acme web3 --image base --cores 1 --memory 512M --disk 10G --tenant-keys
  go plan acme
  [ "$status" -ne 0 ]; [[ "$stderr" == *"lab does not offer base (it offers debian-13-20261101, debian-13-20261217)"* ]]
}

@test "images: another tenant's name, file, volume and VM are as ones that nobody has" {
  local a b i=0 v
  made acme; made beta
  theirs beta gold
  ok image list --tenant acme --json; [[ "$output" != *gold* && "$output" != *beta* ]]
  go image show acme gold --json; refused 1 "name unknown"; a="$stderr"
  go image show acme none --json; refused 1 "name unknown"; b="$stderr"
  [ "${a//gold/X}" = "${b//none/X}" ]
  go image remove acme gold --json; refused 1 "name unknown"
  for v in gold none ctm.beta.gold ctm.beta.gold.qcow2; do
    i=$((i + 1))
    W2="$v" yq -i '.instances.web2 = {"image": strenv(W2), "cores": 1, "memory": "512M", "disk": "10G"}' "$(F acme)"
    go plan acme
    [ "$status" -ne 0 ]; [[ "$stderr" == *"lab does not offer $v (it offers debian-13-20261101, debian-13-20261217)"* ]]
  done
  go instance create acme web4 --image nas-images:import/ctm.beta.gold.qcow2 --cores 1 --memory 512M --disk 10G --tenant-keys --json; refused 64 "image invalid"
  yq -i '.instances.web2.image = "nas-images:import/ctm.beta.gold.qcow2"' "$(F acme)"
  go plan acme; [ "$status" -ne 0 ]; [[ "$stderr" == *"does not offer nas-images:import/ctm.beta.gold.qcow2"* ]]
  yq -i 'del(.instances.web2)' "$(F acme)"
  # an instance by another's name, or by its VM's ID
  yq -i '.instances.db1 = .instances.web1 | del(.instances.web1)' "$(F beta)"; made beta
  for v in db1 4300201 4300101; do go image create acme x --instance "$v" --json; refused 1 "instance unknown"; done
  [ "$(asked)" = 0 ]
}

@test "images: a name that is no name, the site's or taken is refused; the quota; a dry run; nothing is asked of cim" {
  local n
  made acme
  for n in Base a.b ../x 'a b' "a;id" '$(id)' "$(printf 'a\nb')" "$(printf 'a%.0s' {1..41})" ctm.beta.x; do
    go image create acme "$n" --instance web1 --json; refused 64 "name invalid"
  done
  for n in debian-13 debian-13-20261217; do
    go image create acme "$n" --instance web1 --json
    [ "$status" -ne 0 ]
    refused 73 "name taken"
  done
  go image create acme x --json; refused 64 "instance required"
  ok image create acme base --instance web1 -n
  [ "$(asked)" = 0 ]
  ok image create acme base --instance web1
  go image create acme base --instance web1 --json; refused 73 "name taken"
  # by the quota, which an update changes; the other tenant's do not count
  theirs beta one; theirs beta two
  ok update acme --images 1
  go image create acme more --instance web1 --json; refused 1 "name exhausted"
  ok update acme --images 2
  ok image create acme more --instance web1
  [ "$(asked create)" = 2 ]
}

@test "images: what cim refuses is said in its words, and a site that keeps none says so" {
  made acme
  echo "65 its disk does not read: encrypted" > "$T/image-no"
  go image create acme base --instance web1 --json; refused 1 "name refused"; [[ "$stderr" == *"does not read: encrypted"* ]]
  echo "75 another image is being made on this node" > "$T/image-no"
  go image create acme base --instance web1 --json; refused 75 "name busy"
  ok instance create acme web2 --image debian-13 --cores 1 --memory 512M --disk 10G --tenant-keys
  go image create acme base --instance web2 --json; refused 1 "instance pending"
  offer 'del(.images.own)'
  go image create acme base --instance web1 --json; refused 69 "site unsupported"
  ok image list --tenant acme
  ok plan acme
  # one that has no images at all, and one whose storage does not answer now
  offer '.images = {"offered": false, "ok": false, "why": "no images storage"}'
  go image create acme base --instance web1 --json; refused 1 "site unsupported"
  offer '.images = {"storage": "nas-images", "images": [], "ok": false, "why": "storage nas-images is not active on pve2"}'
  go image create acme base --instance web1 --json; refused 1 "site unavailable"
}

@test "images: a tenant that has some is not destroyed" {
  made acme
  ok image create acme base --instance web1
  typed acme destroy acme
  [ "$status" -ne 0 ]; [[ "$output" == *"has images at lab: remove each first"* ]]
  ok image remove acme base
  typed acme destroy acme
  [ "$status" -eq 0 ]
}

@test "images: ctm show has how many of the quota as last asked, and when; it asks no site; not once one was saved or removed" {
  local how kept="$XDG_CACHE_HOME/anfs/tools/ctm/sites/lab/images" was
  q() { "$CTM" show acme --json | jq -c '[.quota[] | select(.name == "images") | [.used, .limit]]'; }
  made acme
  # not asked yet
  [ "$(q)" = '[]' ]
  ok image list --site lab
  [ "$(q)" = '[["0","5"]]' ]
  ok image create acme base --instance web1
  [ "$(q)" = '[["1","5"]]' ]
  theirs beta gold; ok image list --tenant acme
  ok update acme --images 2
  : > "$T/cim.log"
  [ "$(q)" = '[["1","2"]]' ]
  ok show acme; [[ "$output" == *"1 of 2, 0 min ago"* ]]
  [[ "$("$CTM" show acme --json | jq -r '.quota[] | select(.name == "images").asked')" =~ ^20[0-9-]+T[0-9:]+Z$ ]]
  [ ! -s "$T/cim.log" ]
  # too old, of a time to come, or not ours
  was="$(<"$kept")"
  for how in "$(( (EPOCHSECONDS - 3601) * 1000000 ))" "$(( (EPOCHSECONDS + 60) * 1000000 ))" 0798840232236110 "" x; do
    printf '%s\n' "$how" "${was#*$'\n'}" > "$kept"
    [ "$(q)" = '[]' ]
  done
  # one that was asked before a change, and is written after it
  printf '%s\n' "$was" > "$kept"; [ "$(q)" = '[["1","2"]]' ]
  ok image remove acme base
  printf '%s\n' "$was" > "$kept"; [ "$(q)" = '[]' ]
  ok image list --site lab; [ "$(q)" = '[["0","2"]]' ]
  # one that began and never ended: what is asked meanwhile is not used either
  echo "$(( (EPOCHSECONDS + 3000) * 1000000 ))" > "$kept.changed"
  ok image list --site lab; [ "$(q)" = '[]' ]
  rm "$kept.changed"; [ "$(q)" = '[["0","2"]]' ]
  # the site keeps none, or cannot say
  for how in 'del(.images.own)' '.images = {"offered": false, "ok": false, "why": "none"}' '.images = {"storage": "nas-images", "images": [], "own": [], "ok": false, "why": "away"}'; do
    offer "$how"; go image list --site lab
    [ "$(q)" = '[]' ]
    [ "$("$CTM" show acme --json | yq -p=json '.quota | length')" = 6 ]
  done
}

@test "lists ask cim for what they need, and a change for the whole; a cim that knows no such item is asked for all" {
  made acme
  : > "$T/cim.log"; ok instance list acme --json; was="$output"
  [[ "$was" == *'"running"'* ]]
  [ "$(<"$T/cim.log")" = "cluster offer --site lab --only api" ]
  : > "$T/cim.log"; ok image list --tenant acme --json; images="$output"
  [ "$(<"$T/cim.log")" = "cluster offer --site lab --only images" ]
  : > "$T/cim.log"; ok plan acme; ok apply acme -y
  [ "$(sort -u "$T/cim.log")" = "cluster offer --site lab" ]
  # its quota and the instance's VM are looked at with the whole offer first
  : > "$T/cim.log"; ok image create acme base --instance web1
  [ "$(head -1 "$T/cim.log")" = "cluster offer --site lab" ]
  ok image remove acme base
  touch "$T/cim-old"
  ok instance list acme --json; [ "$output" = "$was" ]
  ok image list --tenant acme --json; [ "$output" = "$images" ]
  rm "$T/cim-old"
  # the way in refused: no list, and why
  offer '.api.ok = false | .api.why = "GET /version as ctm: 401"'
  go instance list acme --json
  [[ "$output$stderr" == *"GET /version as ctm: 401"* ]]
  no_secret
}
