# What a router's member runs, as root, when cim gives it the site's public addresses (sh/public.sh
# sends it over ssh as the command, the table on stdin): the table into the router's sets, all of it or
# nothing; the connections of what changed ended; the table kept on the disk, where nftables.conf reads
# it; and the mark that this member has it, which a restart takes away (/run) and keepalived looks at.
# Prints written or unchanged; 3 when the member's rules have no such sets (they are the router's
# before the site had a public block). $1: how many times to look for the sets, 2 s apart (a member just
# made is still at its first boot).
set -euo pipefail
dir=/etc/cim run=/run/cim
file=$dir/public.nft
command -v conntrack >/dev/null || { echo "no conntrack in this router's image" >&2; exit 1; }
umask 022
mkdir -p "$dir" "$run"
new=$(mktemp "$dir/.public.XXXXXX")
trap 'rm -f "$new"' EXIT
cat > "$new"
chmod 0644 "$new"
[[ "$(tail -n 1 "$new")" == "# cim: the end" ]] || { echo "the table came cut short: nothing loaded" >&2; exit 1; }
for ((i = 1; ; i++)); do
  ! nft list set inet filter public_open >/dev/null 2>&1 || break
  ((i < ${1:-1})) || exit 3
  sleep 2
done
said=written
if [[ -e "$run/public" ]] && cmp -s "$new" "$file"; then said=unchanged; fi
nft -f "$new"
# as it was, and now in the rules again, had somebody changed them
[[ "$said" == written ]] || { echo "$said"; exit 0; }
# A connection that stands goes on whatever the sets say (established comes first): end those to an
# address that goes elsewhere now, or has other ports open. One that is still allowed is taken up again
# by its next packet. Those a VM opened itself end only when its address is no longer its own.
if [[ -f "$file" ]]; then
  while read -r _ _ public to open; do
    ! grep -qxF "# address $public $to $open" "$new" || continue
    conntrack -D --orig-dst "$public" >/dev/null 2>&1 || true
    grep -qF "# address $public $to " "$new" || conntrack -D --reply-dst "$public" >/dev/null 2>&1 || true
  done < <(grep '^# address ' "$file")
fi
sync "$new"
mv "$new" "$file"
trap - EXIT
: > "$run/public"
echo "$said"
