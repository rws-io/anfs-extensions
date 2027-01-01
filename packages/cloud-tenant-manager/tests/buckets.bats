#!/usr/bin/env bats
# A tenant's buckets and their keys: whose a name is, the quota, and that a secret is said once and
# kept nowhere. Garage is a stand-in (fake-garage.py); that the same calls do this at the real one, and that
# a bucket is emptied there (--force), is tried by hand on a NAS.

bats_require_minimum_version 1.5.0
load helper
setup() { ctm_setup; rpc_setup; storage_site; tenant acme 1 '{}'; tenant beta 2 '{}'; }
teardown() {
  [[ -z "${GARAGE_PID:-}" ]] || kill "$GARAGE_PID" 2>/dev/null || true
  [[ -z "${DOOR_PID:-}" ]] || kill "$DOOR_PID" 2>/dev/null || true
  ctm_teardown
}

# The site's NAS has storage, 20G in all
storage_site() {
  local i
  openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=x -addext 'subjectAltName=IP:127.0.0.1' \
    -addext 'keyUsage=critical,digitalSignature,keyCertSign' -keyout "$T/g.key" -out "$T/g.crt" 2>/dev/null
  GARAGE="$T/garage.json"
  python3 "$PKG/tests/fake-garage.py" "$GARAGE" "$T/g.crt" "$T/g.key" "$T/gport" "$T/garage.log" 3>&- >"$T/garage.out" 2>&1 &
  GARAGE_PID=$!
  for i in $(seq 100); do [[ ! -s "$T/gport" ]] || break; sleep 0.05; done
  (umask 077; echo tok1.garagetokensecret > "$T/garage-token")
  A="https://127.0.0.1:$(cat "$T/gport")" T="$T" offer '.buckets = {"offered": true, "ok": true, "endpoint": "https://storage.sin.example.com", "domain": "storage.sin.example.com",
    "region": "sin", "address": "127.0.0.1", "port": 1, "admin": strenv(A), "token_file": strenv(T) + "/garage-token", "admin_certificate": strenv(T) + "/g.crt", "certificate": "site", "limit": 21474836480}'
}
go() { run --separate-stderr "$CTM" "$@"; echo "$*: $status: $output$stderr"; }
ok() { go "$@"; [ "$status" -eq 0 ]; }
# acme is not applied here, so its test fails for the pool: the bucket's own row is what counts
fine() { go test acme; [[ "$output" =~ bucket\ $1\ +ok ]]; }
refused() { [ "$status" -eq "$1" ]; [ "$(yq -p=json -oy '.field + " " + .code' <<< "${stderr_lines[-1]}")" = "$2" ]; }
res() { grep '^{"result"' <<< "$output" | yq -p=json -o=json -I=0 ".result${1:-}"; }
g() { yq -p=json -o=json -I=0 "$1" "$GARAGE"; }

@test "buckets: made at once, private, with its size; public and its origins changed; no apply, no cluster" {
  ok bucket create acme acme-uploads --max-size 5G --cors-origin https://a.example --cors-origin https://b.example:8443 --json
  [ "$(res '| [.tenant, .site, .name, .max_size, .public, .url, .endpoint, .region, .certificate]')" = '["lab/acme","lab","acme-uploads","5G",false,"https://acme-uploads.storage.sin.example.com","https://storage.sin.example.com","sin","site"]' ]
  [ "$(res .cors_origins)" = '["https://a.example","https://b.example:8443"]' ]
  [ "$(g '.buckets[0] | [.quotas.maxSize, .websiteAccess, .corsRules[0].AllowedOrigin]')" = '[5368709120,false,["https://a.example","https://b.example:8443"]]' ]
  ok bucket update acme acme-uploads --public --no-cors --json
  [ "$(res .changed)" = '["cors_origins","public"]' ]
  [ "$(g '.buckets[0] | [.quotas.maxSize, .websiteAccess, .corsRules]')" = '[5368709120,true,null]' ]
  ok bucket update acme acme-uploads --public --json
  [ "$(res .changed)" = '[]' ]
  ok bucket update acme acme-uploads --no-public --max-size 6G
  yq -i -p=json -o=json '.buckets[0].bytes = 42 | .buckets[0].objects = 3' "$GARAGE"
  ok bucket list acme --json
  [ "$(yq -p=json -o=json -I=0 '.[0] | [.name, .status, .max_size, .bytes, .objects, .public, .keys]' <<< "$output")" = '["acme-uploads","ok","6G",42,3,false,0]' ]
  ok bucket show acme acme-uploads
  [[ "$output" == *"https://acme-uploads.storage.sin.example.com"* ]]
  fine acme-uploads
  go __complete bucket-key create acme ""; [[ "$output" == *acme-uploads* ]]
  go __complete bucket-key create beta ""; [[ "$output" != *acme-uploads* ]]
  [ ! -s "$FAKE_TOFU_LOG" ]
  # the storage alone is asked of cim, but for a tenant's test
  : > "$T/cim.log"
  ok bucket list acme; ok bucket show acme acme-uploads; ok storage-pool list --site lab
  [ "$(sort "$T/cim.log" | uniq -c | xargs)" = "3 cluster offer --site lab --only buckets" ]
  : > "$T/cim.log"
  go test acme; grep -qx 'cluster offer --site lab' "$T/cim.log"; run ! grep -- --only "$T/cim.log"
  # opened behind ctm's back: said, and put back
  yq -i -p=json -o=json '.buckets[0].websiteAccess = true' "$GARAGE"
  go test acme; [ "$status" -eq 1 ]; [[ "$output" == *"it is public"* ]]; run ! fine acme-uploads
  ok bucket update acme acme-uploads --no-public; fine acme-uploads
  ok show acme --json
  [ "$(yq -p=json -o=json -I=0 '.quota[] | select(.name == "storage") | [.used, .limit]' <<< "$output")" = '["6G","10G"]' ]
}

@test "buckets: a name is one tenant's among all: taken does not say whose; another's is as one that is not there; held after it is removed" {
  ok bucket create acme files
  go bucket create beta files --json; refused 73 "name taken"
  [[ "$output$stderr" != *acme* ]]
  local c
  for c in "bucket show beta files" "bucket update beta files --public" "bucket remove beta files"; do go $c --json; refused 1 "name unknown"; done
  go bucket-key create beta files app --json; refused 1 "bucket unknown"
  go bucket create acme files --json; refused 73 "name taken"
  ok bucket remove acme files
  [ "$(g .buckets)" = "[]" ]
  go bucket create beta files --json; refused 73 "name taken"
  # 30 days after, anyone's
  yq -i -p=json -o=json '.released.files.at -= 2592001' "$STATE/sites/lab/buckets.json"
  ok bucket create beta files
  # one Garage has and ctm's list does not is nobody's to take
  yq -i -p=json -o=json '.buckets[0].globalAliases = ["stray"]' "$GARAGE"
  go bucket create acme stray --json; refused 73 "name taken"
  [ "$("$CTM" bucket list acme --json)" = "[]" ]
  for c in ab Files a.b -ab ab- xn--a cim-x "$(printf 'a%.0s' {1..64})"; do go bucket create acme --json -- "$c"; [ "$status" -ne 0 ]; done
  [ "$(g '.buckets | length')" = 1 ]
}

@test "buckets: the quota holds their sizes together, and the site's storage all tenants'" {
  ok bucket create acme one --max-size 6G
  go bucket create acme two --max-size 5G --json; refused 1 "max_size quota"
  ok bucket create acme two --max-size 4G
  go bucket update acme two --max-size 5G --json; refused 1 "max_size quota"
  go update acme --storage 9G --json; refused 1 "storage invalid" || refused 64 "storage invalid"
  ok update acme --storage 15G
  [ "$(yq .quota.storage "$ANFS_CTM_TENANTS_DIR/lab/acme/tenant.yml")" = 15G ]
  ok bucket update acme two --max-size 5G
  # 20G at the site, 11 given
  ok update beta --storage 1T
  go bucket create beta big --max-size 10G --json; refused 1 "max_size exhausted"
  ok bucket create beta big --max-size 9G
  ok update beta --storage 9G
  ok validate
  go bucket create acme three --max-size 5 --json; refused 1 "max_size invalid"
  go bucket create acme three --cors-origin a.example/x --json; refused 1 "cors_origin invalid"
}

@test "buckets: a key's secret is in the one answer and nowhere else; read only is; removed, it is gone" {
  ok bucket create acme files
  ok bucket-key create acme files app --json
  local secret at
  secret="$(res .secret_access_key | tr -d '"')" at="$(res .access_key_id | tr -d '"')"
  [[ "$secret" == garagekeysecret* ]]
  [ "$(res '| [.bucket, .name, .access, .endpoint, .region]')" = '["files","app","read_write","https://storage.sin.example.com","sin"]' ]
  ok bucket-key create acme files reader --access read_only
  [[ "$output" == *"secret_access_key  garagekeysecret"* && "$output" == *"access_key_id      GK"* ]]
  [ "$(g '[.buckets[0].keys[].permissions.write]')" = "[true,false]" ]
  # neither a key's nor ctm's own at Garage is kept or logged
  ! grep -rl -e garagekeysecret -e garagetokensecret "$HOME" "$T/infra"
  ok bucket-key list acme --json
  [ "$(yq -p=json -o=json -I=0 '[.[] | [.name, .access]]' <<< "$output")" = '[["app","read_write"],["reader","read_only"]]' ]
  [[ "$output" != *secret* ]]
  go bucket-key create acme files app --json; refused 73 "name taken"
  go bucket-key create acme files x --access all --json; refused 1 "access invalid"
  ok bucket-key remove acme files app -n
  [ "$(g '.keys | length')" = 2 ]
  ok bucket-key remove acme files app
  [[ "$(g .keys)" != *"$at"* ]]
  go bucket-key remove acme files app --json; refused 1 "name unknown"
  # one that Garage has with more than it should is said
  yq -i -p=json -o=json '.buckets[0].keys[0].permissions.owner = true' "$GARAGE"
  go test acme; [ "$status" -eq 1 ]; [[ "$output" == *"the key reader may not do what it should, or more"* ]]
}

@test "buckets: one with objects is not removed, and a tenant with buckets is not destroyed" {
  ok apply acme -y
  ok bucket create acme files; ok bucket-key create acme files app
  yq -i -p=json -o=json '.buckets[0].objects = 2 | .buckets[0].bytes = 9' "$GARAGE"
  go bucket remove acme files --json; refused 1 "name not_empty"
  [ "$(g '[(.buckets | length), (.keys | length)]')" = "[1,1]" ]
  ok bucket remove acme files --force -n
  [ "$(g '.buckets | length')" = 1 ]
  go destroy acme; [ "$status" -ne 0 ]; [[ "$stderr" == *"lab/acme has buckets at lab"* ]]
  yq -i -p=json -o=json '.buckets[0].objects = 0' "$GARAGE"
  ok bucket remove acme files
  [ "$(g '[.buckets, .keys]')" = "[[],[]]" ]
}

@test "buckets: a making that did not end is pending, its tenant's alone, and taken up again; the storage away" {
  yq -i -p=json -o=json '.down = ["UpdateBucket"]' "$GARAGE"
  go bucket create acme files --json; refused 1 "site refused"
  [ "$("$CTM" bucket list acme --json 2>/dev/null | yq -p=json '.[0].status')" = pending ]
  go bucket create beta files --json; refused 73 "name taken"
  yq -i -p=json -o=json '.down = []' "$GARAGE"
  ok bucket create acme files
  [ "$(g '.buckets | length')" = 1 ]
  fine files
  kill "$GARAGE_PID"; wait "$GARAGE_PID" 2>/dev/null || true
  ok bucket list acme --json
  [ "$(yq -p=json -o=json -I=0 '.[0] | [.name, .bytes]' <<< "$output")" = '["files",null]' ]
  go bucket create acme more --json; refused 1 "site unconfirmed"
  run ! fine files
  # a site whose NAS has none
  offer '.buckets = {"offered": false, "ok": false, "why": "the site'"'"'s NAS has no buckets"}'
  go bucket create beta x-files --json; refused 1 "site unavailable"
  ok plan beta
}

@test "buckets: by rpc, as the door has them" {
  rpc ctm.bucket.create '{"tenant": "acme", "name": "files", "max_size": "2G", "public": true}'
  [ "$status" -eq 0 ]; [[ "$output" == *'"public":true'* ]]
  rpc ctm.bucket_key.create '{"tenant": "acme", "bucket": "files", "name": "app", "access": "read_only"}'
  [ "$status" -eq 0 ]; [[ "$output" == *garagekeysecret* ]]
  rpc ctm.bucket.list '{"tenant": "acme"}' read
  [[ "$output" == *'"name":"files"'* && "$output" != *garagekeysecret* ]]
  ! grep -rl garagekeysecret "$HOME"
  local m
  for m in bucket.list bucket.show bucket.create bucket.update bucket.remove bucket_key.list bucket_key.create bucket_key.remove; do
    python3 -IB "$PKG/home/.local/lib/anfs/tools/ctm/sh/door.py" methods | grep -qx "ctm.$m" || { echo "$m"; false; }
  done
}

@test "buckets: one that is emptied keeps nobody waiting, takes no key and no change, and its removal goes on where it ended" {
  ok bucket create acme files; ok bucket-key create acme files app
  yq -i -p=json -o=json '.buckets[0].objects = 2 | .buckets[0].bytes = 9' "$GARAGE"
  # what is asked while the objects go; then the emptying ends half way, and the second time to its end
  cat > "$T/during.py" <<'PY'
import json, os, runpy, subprocess, sys
m = runpy.run_path(sys.argv[1]); out = open(os.environ["T"] + "/during.out", "w")
def empty(self, name, id, owner):
    for c in json.loads(os.environ["DURING"]):
        p = subprocess.run([os.environ["CTM"], *c, "--json"], capture_output=True, text=True)
        out.write(f"{' '.join(c)}: {p.returncode} {p.stdout}{p.stderr}\n"); out.flush()
    if os.environ.get("HALF"):
        raise OSError("cut")
    g = json.load(open(os.environ["GARAGE"])); g["buckets"][0]["objects"] = 0; json.dump(g, open(os.environ["GARAGE"], "w"))
m["Garage"].empty = empty
r = json.load(sys.stdin)
try:
    print(json.dumps(m["main"]("remove", r)))
except OSError as e:
    print("ended:", e)
PY
  req="$(S="$STATE/sites/lab/buckets.json" yq -n -o=json -I=0 '{"site": "lab", "owner": (load(strenv(S)).buckets.files.owner), "name": "files", "force": true, "list": strenv(S)}')"
  req="$(R="$req" yq -p=json -o=json -I=0 '{"offer": .buckets} as $o | strenv(R) | from_json | . * $o' "$FAKE_OFFER")"
  export T CTM GARAGE DURING='[["bucket","create","beta","theirs"],["bucket-key","create","acme","files","late"],["bucket","update","acme","files","--public"],["bucket","list","acme"]]'
  HALF=1 run python3 -IB "$T/during.py" "$PKG/home/.local/lib/anfs/tools/ctm/sh/buckets.py" <<< "$req"
  [[ "$output" == *"ended: cut"* ]] || { echo "$output"; false; }
  grep -q '^bucket create beta theirs: 0 ' "$T/during.out" || { cat "$T/during.out"; false; }
  grep -q '^bucket-key create acme files late: 1 .*pending' "$T/during.out"
  grep -q '^bucket update acme files --public: 1 .*pending' "$T/during.out"
  grep -q '"status": *"removing"' "$T/during.out"
  go test acme; [ "$status" -eq 1 ]
  DURING='[]' run python3 -IB "$T/during.py" "$PKG/home/.local/lib/anfs/tools/ctm/sh/buckets.py" <<< "$req"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$("$CTM" bucket list acme --json)" = "[]" ]
  [ "$("$CTM" bucket list beta --json | yq -p=json '.[0].name')" = theirs ]
}

@test "storage-pool list: what the site has and what is left; nothing at a site with none" {
  ok bucket create acme files --max-size 5G
  ok storage-pool list --site lab --json
  [ "$(yq -p=json -o=json -I=0 '.[0] | [.total, .free, .region, .endpoint, .certificate]' <<< "$output")" = '["20G","15G","sin","https://storage.sin.example.com","site"]' ]
  offer 'del(.buckets)'
  ok storage-pool list --site lab --json
  [ "$output" = "[]" ]
}

@test "buckets: the list is copied off the host after each change; without a copy a warning, and the change stands" {
  local d="$T/nas/ctm/lab" list="$STATE/sites/lab/buckets.json" i
  export ANFS_CTM_SNAPSHOTS="$T/nas"
  ok bucket create acme files --json; [[ "$stderr" != *warning* ]]
  cmp "$d/$(ls "$d" | tail -1)" "$list"
  [ "$(stat -c %a "$d" "$d/$(ls "$d" | tail -1)" | xargs)" = "700 600" ]
  i="$(ls "$d" | wc -l)"; ok bucket show acme files; [ "$(ls "$d" | wc -l)" = "$i" ]
  for i in $(seq 12); do python3 -IB "$PKG/home/.local/lib/anfs/tools/ctm/sh/buckets.py" copy "$list" "$d"; done
  [ "$(ls "$d" | wc -l)" = 10 ]
  ok bucket-key create acme files app
  cmp "$d/$(ls "$d" | tail -1)" "$list"; [ "$(ls "$d" | wc -l)" = 10 ]
  # lost, and put back as the help says
  rm "$list"; [ "$("$CTM" bucket list acme --json)" = "[]" ]
  install -D -m 600 "$d/$(ls "$d" | tail -1)" "$list"
  fine files
  # the share does not take it
  : > "$T/full"; export ANFS_CTM_SNAPSHOTS="$T/full"
  ok bucket update acme files --public; [[ "$stderr" == *"warning"*"no copy of lab's list"* ]]
  ok bucket update acme files --no-public --json; [[ "$stderr$output" == *"no copy of lab's list"* ]]
  [ "$(res .public)" = false ]
}

@test "buckets: a tenant of the same name in another environment is another: it sees none, has no key and removes none" {
  ok bucket create acme files --max-size 2G
  ok bucket-key create acme files app
  [ "$(yq -p=json '.buckets.files.owner' "$STATE/sites/lab/buckets.json")" = lab/acme ]
  # a second file, which ctm itself would not make
  mkdir -p "$ANFS_CTM_TENANTS_DIR/prod"; cp -R "$ANFS_CTM_TENANTS_DIR/lab/acme" "$ANFS_CTM_TENANTS_DIR/prod/acme"
  ok bucket list prod/acme --json; [ "$output" = "[]" ]
  ok bucket-key list prod/acme --json; [ "$output" = "[]" ]
  go __complete bucket-key create prod/acme ""; [[ "$output" != *files* ]]
  go bucket show prod/acme files --json; refused 1 "name unknown"
  [[ "$stderr" == *"acme has no bucket files"* && "$stderr" != *"lab/acme"* ]]
  go bucket remove prod/acme files --force -y --json; refused 1 "name unknown"
  go bucket-key create prod/acme files mine --json; refused 1 "bucket unknown"
  go bucket-key remove prod/acme files app -y --json; refused 1 "bucket unknown"
  go bucket update prod/acme files --public --json; [ "$status" -ne 0 ]
  go bucket create prod/acme files --json; [ "$status" -ne 0 ]
  # the first's is as it was
  [ "$(g '.buckets[0] | [.websiteAccess, (.keys | length)]')" = '[false,1]' ]
  ok bucket show lab/acme files; ok bucket-key list lab/acme --json
  [ "$(yq -p=json length <<< "$output")" = 1 ]
}
