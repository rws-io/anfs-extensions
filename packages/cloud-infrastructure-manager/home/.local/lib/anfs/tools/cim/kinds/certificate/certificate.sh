#!/usr/bin/env bash
# certificate.sh: one certificate, got and renewed by lego (ACME, DNS-01 at Cloudflare), and handed to the
# services that use it. The certificate kind's apply runs it, and its timer, as cim's account.
#
#   certificate.sh --dir <secrets dir> --acme <lego's name for a CA, or a directory's URL>
#                  [--for <services entry>]... [--hand | --look] <name>...
#
#   <dir>/cloudflare-token   read by lego alone, from the file; never in an argument, never printed
#   <dir>/certificate.pem    0600: the certificate, its chain and its key
#   <dir>/lego/<ca>/         lego's own: the account, the certificate
#   <dir>/handed/<entry>     the sha256 of the certificate last handed to <entry>
#
# lego renews a certificate once a third of its life is left (or when the CA asks), or gets another when the
# names differ. --look changes nothing and says what there is, as JSON: {there, same_ca, names: [...], left: the
# share of its life left, in percent, days}. --hand (the timer's): an entry that does not have this certificate yet is applied (cim service
# apply), when it is ok as declared: one edited since its last apply is the person's to apply, and the run
# says so and fails. An apply of the kind hands nothing over: it holds the site's lock.
set -euo pipefail
umask 077

LEGO=docker.io/goacme/lego:v5.10.3@sha256:0fa29493509862be957ae838f71b1694dc62f57bd39deedad339b9d62d43bbf3

say() { printf 'certificate: %s\n' "$*" >&2; }

dir="" acme="" hand=false look=false
entries=() names=()
while (( $# )); do
  case "$1" in
    --dir) dir="$2"; shift 2 ;;
    --acme) acme="$2"; shift 2 ;;
    --for) entries+=("$2"); shift 2 ;;
    --hand) hand=true; shift ;;
    --look) look=true; shift ;;
    -*) say "no such option: $1"; exit 64 ;;
    *) names+=("$1"); shift ;;
  esac
done
[[ -n "$dir" && -n "$acme" && ${#names[@]} -gt 0 ]] || { say "--dir, --acme and a name are needed"; exit 64; }

token="$dir/cloudflare-token" pem="$dir/certificate.pem"
# a CA's own directory: a certificate of the staging one is never taken for the other's
store="$dir/lego/${acme//[^A-Za-z0-9]/-}"
new="$store/certificates/certificate.pem"

if $look; then
  [[ -f "$pem" ]] || { echo '{"there": false}'; exit 0; }
  san="$(openssl x509 -in "$pem" -noout -ext subjectAltName | grep -o 'DNS:[^, ]*' | cut -c5- | sort | sed 's/.*/"&"/' | paste -sd, -)"
  from="$(date -d "$(openssl x509 -in "$pem" -noout -startdate | cut -d= -f2)" +%s)"
  to="$(date -d "$(openssl x509 -in "$pem" -noout -enddate | cut -d= -f2)" +%s)"
  left=$(( to - $(date +%s) )) same=true
  cmp -s "$pem" "$new" || same=false
  printf '{"there": true, "same_ca": %s, "left": %d, "days": %d, "names": [%s]}\n' \
    "$same" $(( left * 100 / (to - from) )) $(( left / 86400 )) "$san"
  exit 0
fi

[[ -s "$token" ]] || { say "no Cloudflare token: $token"; exit 77; }
exec 9> "$dir/.lock"
flock -w 600 9 || { say "another run holds $dir/.lock"; exit 75; }

mkdir -p "$store"
args=()
for n in "${names[@]}"; do args+=(--domains "$n"); done

rc=0
# the resolvers are named: at home, a forward sends the zone to the site's own DNS, which has no challenge in it
podman run --rm --read-only --cap-drop all --security-opt no-new-privileges --memory 256m \
  -v "$store:/data" -v "$token:/token:ro" -e CF_DNS_API_TOKEN_FILE=/token "$LEGO" \
  --log.format text run --accept-tos --no-random-sleep --server "$acme" --path /data \
  --cert.name certificate --force-cert-domains --key-type EC256 --pem \
  --dns cloudflare --dns.resolvers 1.1.1.1:53 --dns.resolvers 1.0.0.1:53 "${args[@]}" >&2 || rc=$?

if (( rc == 0 )) && ! cmp -s "$new" "$pem"; then
  openssl x509 -in "$new" -noout -checkend 0 >/dev/null || { say "what lego left is not a certificate that holds now"; exit 65; }
  cp "$new" "$pem.new"
  mv "$pem.new" "$pem"
  say "new: ${names[*]}, until $(openssl x509 -in "$pem" -noout -enddate | cut -d= -f2)"
fi
(( rc == 0 )) || say "lego failed ($rc); the certificate stays as it was"

if $hand && [[ -f "$pem" ]]; then
  sum="$(sha256sum < "$pem" | cut -d' ' -f1)"
  mkdir -p "$dir/handed"
  for e in "${entries[@]}"; do
    [[ "$(cat "$dir/handed/$e" 2>/dev/null)" != "$sum" ]] || continue
    status="$(cim service show "$e" --json 9>&- | yq -p=json -oy -r '.status // ""')" || status=""
    if [[ "$status" != ok ]]; then
      say "not handed to $e, which is ${status:-not known}: cim service apply $e, when it is as you want it"
      rc=1
    elif cim service apply "$e" -y 9>&- >&2; then
      printf '%s\n' "$sum" > "$dir/handed/$e"
      say "handed to $e"
    else
      say "the apply of $e failed"
      rc=1
    fi
  done
fi
exit "$rc"
