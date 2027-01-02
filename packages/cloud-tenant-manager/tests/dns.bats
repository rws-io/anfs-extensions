#!/usr/bin/env bats
# A tenant's DNS: which domains it may have, whose a zone is, its records and what is written of them. The server is a
# stand-in (fake-pdns.py); that PowerDNS does the same with these calls is tried by hand, with its proxy.

bats_require_minimum_version 1.5.0
load helper
setup() { ctm_setup; rpc_setup; dns_site; tenant acme 1 '{}'; tenant beta 2 '{}'; }
teardown() {
  [[ -z "${PDNS_PID:-}" ]] || kill "$PDNS_PID" 2>/dev/null || true
  [[ -z "${DOOR_PID:-}" ]] || kill "$DOOR_PID" 2>/dev/null || true
  ctm_teardown
}

# The site has DNS: it gives names of example.com, rws.example.com is its own
dns_site() {
  local i https udp
  openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=x -addext 'subjectAltName=IP:127.0.0.1' \
    -addext 'keyUsage=critical,digitalSignature,keyCertSign' -keyout "$T/d.key" -out "$T/d.crt" 2>/dev/null
  PDNS="$T/pdns.json"
  python3 "$PKG/tests/fake-pdns.py" "$PDNS" "$T/d.crt" "$T/d.key" "$T/dports" "$T/pdns.log" 3>&- >"$T/pdns.out" 2>&1 &
  PDNS_PID=$!
  for i in $(seq 100); do [[ ! -s "$T/dports" ]] || break; sleep 0.05; done
  read -r https udp < "$T/dports"
  (umask 077; echo dnstokensecret > "$T/dns-token")
  export _CTM_RESOLVERS="127.0.0.1#$udp"
  H="$https" U="$udp" T="$T" offer '.dns = {"offered": true, "ok": true, "api": "https://127.0.0.1:" + strenv(H), "token_file": strenv(T) + "/dns-token", "certificate": strenv(T) + "/d.crt",
    "server": "127.0.0.1", "port": (strenv(U) | to_number), "nameservers": ["ns.rws.example.com"], "parents": ["example.com"], "reserved": ["rws.example.com"]}'
}
go() { run --separate-stderr "$CTM" "$@"; echo "$*: $status: $output$stderr"; }
ok() { go "$@"; [ "$status" -eq 0 ]; }
refused() { [ "$status" -eq "$1" ]; [ "$(yq -p=json -oy '.field + " " + .code' <<< "${stderr_lines[-1]}")" = "$2" ]; }
res() { grep '^{"result"' <<< "$output" | yq -p=json -o=json -I=0 ".result${1:-}"; }
d() { yq -p=json -o=json -I=0 "$1" "$PDNS"; }
d_set() { yq -p=json -o=json "$1" "$PDNS" > "$PDNS.set" && mv "$PDNS.set" "$PDNS"; }
given() { ok dns-grant create acme acme.example.com; ok dns-zone create acme acme.example.com; }

@test "dns: a grant: the operator's, in tenant.yml; what is reserved, another's, public or outside is refused" {
  ok apply acme -y
  ok dns-grant create acme Acme.Example.com. --json
  [ "$(res '| [.tenant, .domain]')" = '["lab/acme","acme.example.com"]' ]
  [ "$(yq -o=json -I=0 .domains "$ANFS_CTM_TENANTS_DIR/lab/acme/tenant.yml")" = '["acme.example.com"]' ]
  grep -q '^ssh_keys' "$ANFS_CTM_TENANTS_DIR/lab/acme/tenant.yml"
  # no apply is due for it
  [ "$("$CTM" list --json | yq -p=json '.[] | select(.tenant == "lab/acme") | .status')" = ok ]
  ok dns-grant list --json
  [ "$(yq -p=json -o=json -I=0 . <<< "$output")" = '[{"domain":"acme.example.com","tenant":"lab/acme"}]' ]
  local c
  for c in example.com rws.example.com sin.rws.example.com acme.example.org com; do
    go dns-grant create beta "$c" --json; [ "$status" -ne 0 ]; [[ "${stderr_lines[-1]}" == *'"domain"'* ]]
  done
  for c in acme.example.com www.acme.example.com; do go dns-grant create beta "$c" --json; refused 73 "domain taken"; done
  # one above a reserved name would hide it
  offer '.dns.reserved += ["a.b.example.com"]'
  go dns-grant create beta b.example.com --json; refused 1 "domain refused"
  d_set '.public = ["shop.example.com"]'
  go dns-grant create beta shop.example.com --json; refused 1 "domain public"
  d_set '.between = ["way.example.com"]'
  go dns-grant create beta way.example.com --json; refused 1 "domain public"
  d_set '.lies = true'
  go dns-grant create beta shop.example.com --json; refused 1 "domain public"
  ok dns-grant create beta lies.example.com; ok dns-grant remove beta lies.example.com
  d_set 'del(.lies)'
  # nobody to ask is no answer
  _CTM_RESOLVERS="127.0.0.1#1" go dns-grant create beta beta.example.com --json; refused 1 "domain unconfirmed"
  [ "$(yq -o=json -I=0 '.domains' "$ANFS_CTM_TENANTS_DIR/lab/beta/tenant.yml")" = "[]" ]
  ok validate
  # written by hand
  yq -i '.domains = ["x.acme.example.com"]' "$ANFS_CTM_TENANTS_DIR/lab/beta/tenant.yml"
  go validate beta; [ "$status" -eq 1 ]; [[ "$output" == *"meets acme.example.com"* ]]
  yq -i '.domains = ["-x.example.com"]' "$ANFS_CTM_TENANTS_DIR/lab/beta/tenant.yml"
  go validate beta; [ "$status" -eq 1 ]
}

@test "dns: a zone is one tenant's: what it may not have is refused in the same words, another's is as one not there" {
  given
  [ "$(d '.zones."acme.example.com." | [.account, .kind]')" = '["lab/lab/acme","Native"]' ]
  ok dns-zone show acme acme.example.com --json
  [ "$(yq -p=json -o=json -I=0 '[.name, .records, .nameservers]' <<< "$output")" = '["acme.example.com",0,["ns.rws.example.com"]]' ]
  go dns-zone create acme acme.example.com --json; refused 73 "zone taken"
  go dns-zone create acme dev.acme.example.com --json; refused 73 "zone taken"
  # reserved, another's, the parent, nobody's: the words differ by the name alone
  local c said="" one
  for c in rws.example.com x.acme.example.com acme.example.com example.com free.example.com; do
    go dns-zone create beta "$c" --json; refused 1 "zone refused"
    one="$(yq -p=json -oy .error <<< "${stderr_lines[-1]}")"; one="${one//zone $c:/zone X:}"
    [[ -z "$said" || "$one" == "$said" ]]; said="$one"
  done
  [[ "$said" != *acme* ]]
  for c in "dns-zone show beta acme.example.com" "dns-zone remove beta acme.example.com --force" "dns-record list beta acme.example.com" \
    "dns-record create beta acme.example.com www A --value 192.0.2.1" "dns-record remove beta acme.example.com www A"; do
    go $c --json; refused 1 "zone unknown"
  done
  ok dns-zone list beta --json; [ "$output" = "[]" ]
  # one in its domain that a ctm of another site made for another tenant is in the way, and not told of
  ok dns-grant create beta beta.example.com
  d_set '.zones."x.beta.example.com." = {"name": "x.beta.example.com.", "account": "far/lab/gamma", "serial": 1, "rrsets": []}'
  go dns-zone create beta beta.example.com --json; refused 1 "zone refused"; [[ "$output$stderr" != *gamma* ]]
  go dns-grant create acme gamma.example.com --json; [ "$status" -eq 0 ]
  # a grant written by hand gives nothing that the site keeps
  yq -i '.domains += ["sin.rws.example.com"]' "$ANFS_CTM_TENANTS_DIR/lab/beta/tenant.yml"
  go dns-zone create beta sin.rws.example.com --json; refused 1 "zone refused"
  for c in 'a b.example.com' 'x;y.example.com' '../zones' '-a.acme.example.com' acme; do go dns-zone create acme --json -- "$c"; refused 1 "zone invalid"; done
}

@test "dns: whose a zone is has the site first: an environment of another name, and the same tenant at two sites" {
  given
  # env is not the site
  mkdir -p "$ANFS_CTM_TENANTS_DIR/prod"; mv "$ANFS_CTM_TENANTS_DIR/lab/beta" "$ANFS_CTM_TENANTS_DIR/prod/beta"
  ok dns-grant create prod/beta beta.example.com
  ok dns-zone create prod/beta beta.example.com; ok dns-record create prod/beta beta.example.com www A --value 192.0.2.1
  [ "$(d '.zones."beta.example.com.".account')" = '"lab/prod/beta"' ]
  # another site's ctm, with a tenant of the same environment and name: another owner
  echo dnstokenfar > "$T/dns-far"; cp "$FAKE_OFFER" "$T/offer.lab"
  local here="$ANFS_CTM_TENANTS_DIR" c
  export ANFS_CTM_TENANTS_DIR="$T/far/tenants" ANFS_CTM_STATE_HOME="$T/far/state"
  mkdir -p "$ANFS_CTM_TENANTS_DIR/lab"; cp -R "$here/lab/acme" "$ANFS_CTM_TENANTS_DIR/lab/acme"
  mv "$ANFS_CTM_TENANTS_DIR/lab/acme/lab.yml" "$ANFS_CTM_TENANTS_DIR/lab/acme/far.yml"; yq -i '.sites = ["far"]' "$ANFS_CTM_TENANTS_DIR/lab/acme/tenant.yml"
  T="$T" offer '.site = "far" | .dns.token_file = strenv(T) + "/dns-far"'
  ok dns-zone list acme --json; [ "$output" = "[]" ]
  for c in "dns-zone show acme acme.example.com" "dns-zone remove acme acme.example.com --force" "dns-record create acme acme.example.com w A --value 192.0.2.9"; do
    go $c --json; refused 1 "zone unknown"
  done
  go dns-zone create acme acme.example.com --json; refused 1 "zone refused"
  go dns-grant create acme beta.example.com --json; refused 73 "domain taken"
  ok dns-grant create acme far.example.com; ok dns-zone create acme far.example.com
  [ "$(d '.zones."far.example.com.".account')" = '"far/lab/acme"' ]
  # a token the server knows by another name than the site's
  offer '.dns.token_file |= sub("dns-far", "dns-token")'
  ok dns-grant create acme odd.example.com
  go dns-zone create acme odd.example.com --json; refused 1 "site refused"; [[ "$stderr" == *"token as far"* ]]
  # the first site's has what it had, and no more; an account without the site (before 0.13.1) is nobody's
  export ANFS_CTM_TENANTS_DIR="$here"; unset ANFS_CTM_STATE_HOME; cp "$T/offer.lab" "$FAKE_OFFER"
  ok dns-zone list acme --json; [ "$(yq -p=json -o=json -I=0 '[.[].name]' <<< "$output")" = '["acme.example.com"]' ]
  d_set '.zones."acme.example.com.".account = "lab/acme"'
  go dns-zone show acme acme.example.com --json; refused 1 "zone unknown"
}

@test "dns: a name of the longest environment and tenant is kept whole as the owner" {
  local env=e234567890123456789012345678901234567890 t=t2345678901234567890
  mkdir -p "$ANFS_CTM_TENANTS_DIR/$env"; mv "$ANFS_CTM_TENANTS_DIR/lab/beta" "$ANFS_CTM_TENANTS_DIR/$env/$t"; yq -i ".name = \"$t\"" "$ANFS_CTM_TENANTS_DIR/$env/$t/tenant.yml"
  ok dns-grant create "$env/$t" long.example.com; ok dns-zone create "$env/$t" long.example.com
  [ "$(d '.zones."long.example.com.".account')" = "\"lab/$env/$t\"" ]
}

@test "dns: records: made, changed, removed, each type; one of a type for a name; a CNAME alone" {
  given
  ok dns-record create acme acme.example.com validator A --value 192.0.2.10 --json
  [ "$(res '| [.name, .zone, .type, .ttl, .values, .fqdn]')" = '["validator","acme.example.com","A",300,["192.0.2.10"],"validator.acme.example.com"]' ]
  go dns-record create acme acme.example.com validator.acme.example.com A --value 192.0.2.11 --json; refused 73 "name taken"
  ok dns-record update acme acme.example.com validator A --value 192.0.2.11 --value 192.0.2.12 --ttl 60 --json
  [ "$(res '| [.values, .ttl, .changed]')" = '[["192.0.2.11","192.0.2.12"],60,["ttl","values"]]' ]
  ok dns-record update acme acme.example.com validator A --ttl 60 --json; [ "$(res .changed)" = '[]' ]
  ok dns-record create acme acme.example.com @ A --value 192.0.2.1
  ok dns-record create acme acme.example.com '*.dev' CNAME --value validator.acme.example.com
  ok dns-record create acme acme.example.com @ MX --value "10 mail.example.org" --value "20 mail2.example.org"
  ok dns-record create acme acme.example.com _sip._tcp SRV --value "10 5 5060 validator.acme.example.com"
  ok dns-record create acme acme.example.com v6 AAAA --value 2001:db8:0::1
  ok dns-record create acme acme.example.com note TXT --value 'say "hi"; \ $(id) ' --value plain
  [ "$(d '.zones[].rrsets[] | select(.type == "TXT") | .records[0].content')" = '"\"say \\\"hi\\\"; \\\\ $(id) \""' ]
  ok dns-record show acme acme.example.com note TXT --json
  [ "$(yq -p=json -o=json -I=0 .values <<< "$output")" = '["plain","say \"hi\"; \\ $(id) "]' ]
  ok dns-record list acme acme.example.com --json
  [ "$(yq -p=json -o=json -I=0 '[.[] | .name + " " + .type]' <<< "$output")" = '["@ A","@ MX","*.dev CNAME","_sip._tcp SRV","note TXT","v6 AAAA","validator A"]' ]
  [ "$(yq -p=json -o=json -I=0 '.[1].data.values' <<< "$output")" = '["10 mail.example.org","20 mail2.example.org"]' ]
  go dns-record create acme acme.example.com validator CNAME --value x.example.org --json; refused 73 "type taken"
  go dns-record create acme acme.example.com '*.dev' A --value 192.0.2.1 --json; refused 73 "type taken"
  go dns-record create acme acme.example.com self CNAME --value self.acme.example.com --json; refused 1 "value invalid"
  go dns-record create acme acme.example.com @ CNAME --value x.example.org --json; refused 1 "type invalid"
  ok dns-record remove acme acme.example.com validator A -n
  ok dns-record show acme acme.example.com validator A
  ok dns-record remove acme acme.example.com validator A
  go dns-record show acme acme.example.com validator A --json; refused 1 "name unknown"
  go dns-record remove acme acme.example.com validator A --json; refused 1 "name unknown"
}

@test "dns: nothing typed reaches the server as it is: names, types, values and TTLs are checked" {
  given
  : > "$T/pdns.log"
  local c
  for c in 192.0.2.256 192.0.2 '192.0.2.1 x' 2001:db8::1 ' '; do
    go dns-record create acme acme.example.com x A --json --value "$c"; refused 1 "value invalid"
  done
  go dns-record create acme acme.example.com x A --json; refused 1 "value required"
  go dns-record create acme acme.example.com y AAAA --json --value fe80::1%eth0; refused 1 "value invalid"
  for c in web 'a b.example.com' 'x.example.com. A 1' '"x".example.com'; do go dns-record create acme acme.example.com y CNAME --json --value "$c"; refused 1 "value invalid"; done
  for c in '10' '70000 mail.example.com' '-1 mail.example.com' '10 20 mail.example.com'; do go dns-record create acme acme.example.com y MX --json --value="$c"; refused 1 "value invalid"; done
  for c in "$(printf 'a%.0s' {1..2049})" 'é'; do go dns-record create acme acme.example.com y TXT --json --value "$c"; refused 1 "value invalid"; done
  for c in 'a b' 'a..b' 'a/b' 'a.*' "$(printf 'a%.0s' {1..64})" 'a;b'; do go dns-record create acme acme.example.com "$c" A --json --value 192.0.2.1; refused 1 "name invalid"; done
  for c in NS SOA ANY 'A B'; do go dns-record create acme acme.example.com y "$c" --json --value 192.0.2.1; refused 1 "type invalid"; done
  for c in 0 29 86401 -5 x; do go dns-record create acme acme.example.com y A --json --value 192.0.2.1 --ttl="$c"; refused 1 "ttl invalid"; done
  # a name outside the zone is one in it
  ok dns-record create acme acme.example.com www.example.org A --value 192.0.2.1 --json
  [ "$(res .fqdn)" = '"www.example.org.acme.example.com"' ]
  # a long text is cut as DNS has it, and read back whole
  c="$(printf 'ab"%.0s' {1..200})"
  ok dns-record create acme acme.example.com long TXT --value "$c"
  [ "$("$CTM" dns-record show acme acme.example.com long TXT --json | yq -p=json -oy '.values[0]')" = "$c" ]
  [ "$(grep -c '^PATCH' "$T/pdns.log")" -le 3 ]
}

@test "dns: the server away: nothing is changed and that is said; an answer that is lost is looked up" {
  given
  d_set '.lost = ["PATCH"]'
  ok dns-record create acme acme.example.com www A --value 192.0.2.1
  d_set '.lost = ["POST"]'
  ok dns-grant create beta beta.example.com; ok dns-zone create beta beta.example.com
  d_set '.lost = [] | .down = ["PATCH"]'
  go dns-record create acme acme.example.com w2 A --value 192.0.2.1 --json; refused 1 "site refused"
  d_set '.down = [] | .away = true'
  go dns-record create acme acme.example.com w2 A --value 192.0.2.1 --json; refused 1 "site unavailable"
  d_set 'del(.away)'
  kill "$PDNS_PID"; wait "$PDNS_PID" 2>/dev/null || true
  go dns-record create acme acme.example.com w3 A --value 192.0.2.1 --json; refused 1 "site unavailable"; [[ "$stderr" == *"nothing is changed"* ]]
  go dns-zone list acme --json; refused 1 "site unavailable"
  go dns-grant remove acme acme.example.com --json; refused 1 "site unavailable"
  [ "$(d '[.zones."acme.example.com.".rrsets[] | select(.type == "A") | .name]')" = '["www.acme.example.com."]' ]
  offer '.dns = {"offered": false, "ok": false, "why": "the site has no DNS for tenants"}'
  go dns-zone list acme --json; refused 1 "site unsupported"; [[ "$stderr" != *now* ]]
  go dns-zone create acme x.acme.example.com --json; refused 1 "site unsupported"
  offer 'del(.dns)'
  go dns-record create acme acme.example.com w4 A --value 192.0.2.1 --json; refused 1 "site unsupported"
  # it has one that cannot be used now
  offer '.dns = {"api": "https://127.0.0.1:1", "ok": false, "why": "no answer from the DNS server"}'
  go dns-zone list acme --json; refused 1 "site unavailable"
  go dns-record create acme acme.example.com w4 A --value 192.0.2.1 --json; refused 1 "site unavailable"
}

@test "dns: a tenant with zones is not destroyed, nor its domain taken back; ctm test asks the server" {
  ok apply acme -y; given
  ok dns-record create acme acme.example.com www A --value 192.0.2.1
  go test acme; [ "$status" -eq 0 ]; [[ "$output" =~ dns-zone\ acme.example.com\ +ok\ +1\ record, ]]
  d_set '.stale = true'; go test acme; [ "$status" -eq 1 ]; [[ "$output" == *"an older copy"* ]]; d_set 'del(.stale)'
  go dns-grant remove acme acme.example.com --json; refused 1 "domain not_empty"
  typed acme destroy acme; [ "$status" -ne 0 ]; [[ "$output" == *"has DNS zones"* ]]
  # its files gone, the server says whose they are
  mv "$ANFS_CTM_TENANTS_DIR/lab/acme" "$T/away"; typed acme destroy lab/acme; [ "$status" -ne 0 ]; [[ "$output" == *"has DNS zones"* ]]; mv "$T/away" "$ANFS_CTM_TENANTS_DIR/lab/acme"
  go dns-zone remove acme acme.example.com --json; refused 1 "zone not_empty"
  ok dns-zone remove acme acme.example.com --force -n; [ "$(d '.zones | length')" = 1 ]
  ok dns-zone remove acme acme.example.com --force; [ "$(d '.zones | length')" = 0 ]
  ok dns-grant remove acme acme.example.com
  [ "$(yq -o=json -I=0 .domains "$ANFS_CTM_TENANTS_DIR/lab/acme/tenant.yml")" = '[]' ]
  go dns-grant remove acme acme.example.com --json; refused 1 "domain unknown"
  go dns-zone create acme acme.example.com --json; refused 1 "zone refused"
  typed acme destroy acme; [ "$status" -eq 0 ]
  ! grep -rl dnstokensecret "$HOME" "$T/infra"
}

@test "dns: a catalog the site names takes each new zone in, for its other servers" {
  offer '.dns.catalog = "catalog.invalid"'
  given
  [ "$(d '.zones."acme.example.com." | [.kind, .catalog]')" = '["Master","catalog.invalid."]' ]
}

@test "dns: on the door: zones and records, and not the grants" {
  ok dns-grant create acme acme.example.com
  rpc ctm.dns_zone.create '{"tenant": "acme", "zone": "acme.example.com"}'; [[ "$output" == *'"name":"acme.example.com"'* ]]
  rpc ctm.dns_record.create '{"tenant": "acme", "zone": "acme.example.com", "name": "www", "type": "TXT", "value": ["a b", "c"], "ttl": "60"}'
  [[ "$output" == *'"values":["a b","c"]'* ]]
  rpc ctm.dns_record.list '{"tenant": "acme", "zone": "acme.example.com"}' read
  [[ "$output" == *'"data":{"values":["a b","c"]}'* && "$output" == *'"ttl":60'* ]]
  run python3 -IB "$PKG/home/.local/lib/anfs/tools/ctm/sh/door.py" methods
  [[ "$output" == *ctm.dns_record.update* && "$output" != *dns_grant* ]]
}

@test "dns: where the site's routers answer, a new instance asks its gateway; its file's own resolvers go first" {
  local m="$XDG_CACHE_HOME/anfs/tools/ctm/sites/lab/lab/acme/tenant.auto.tfvars.json"
  ok plan acme; [ "$(yq -p=json -o=json -I=0 .tenant.dns "$m")" = '["1.1.1.1","9.9.9.9"]' ]
  offer '.dns.resolver = "gateway"'
  ok plan acme; [ "$(yq -p=json -o=json -I=0 '[.tenant.dns[0] == .tenant.gateway, .tenant.dns | length]' "$m")" = '[true,1]' ]
  yq -i '.networks.default.dns = ["192.0.2.53"]' "$ANFS_CTM_TENANTS_DIR/lab/acme/lab.yml"
  ok plan acme; [ "$(yq -p=json -o=json -I=0 .tenant.dns "$m")" = '["192.0.2.53"]' ]
}
