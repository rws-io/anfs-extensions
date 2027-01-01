#!/bin/sh
# cim (roles/proxmox): the node's new network, taken back when nobody reaches the node on it.
# Run by cim-network-guard.service: started once by cim, and at every boot until cim has seen the
# node come back from one.
#   interfaces.cim-new   what cim wants, put there by it: made the configuration here
#   interfaces.cim-old   what was there: here as long as the new one is not settled
#   /run/cim-network-ok  cim reached the node on it, this boot (gone with a reboot)
# interfaces.new is Proxmox's own, moved over the configuration at the next boot (pvenetcommit):
# ifupdown2's install leaves the network of before in it. It goes, or it would undo the change.
# Not reached in time: the old file back, and a reboot, which starts from it alone.
set -u
f="${CIM_INTERFACES:-/etc/network/interfaces}"
ok="${CIM_NETWORK_OK:-/run/cim-network-ok}"
wait="${1:-300}"

if [ -s "$f.cim-new" ]; then
  [ -e "$f.cim-old" ] || { cp -p "$f" "$f.cim-tmp" && mv "$f.cim-tmp" "$f.cim-old"; } || exit 1
  mv "$f.cim-new" "$f"
  rm -f "$f.new"
  sync
  # cim's answer goes out first
  sleep 3
  ifreload -a
fi
[ -e "$f.cim-old" ] || exit 0

n=0
while [ "$n" -lt "$wait" ]; do
  if [ -e "$ok" ] || [ ! -e "$f.cim-old" ]; then exit 0; fi
  sleep 1
  n=$((n + 1))
done
echo "nobody reached this node on its new network in $wait s: the old one is back, and it reboots"
cp -p "$f" "$f.cim-refused"
mv "$f.cim-old" "$f"
rm -f "$f.new"
sync
systemctl disable cim-network-guard.service
systemctl reboot || systemctl reboot --force
