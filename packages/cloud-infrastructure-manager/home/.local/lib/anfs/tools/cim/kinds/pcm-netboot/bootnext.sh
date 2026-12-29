# On the node, as root (sh -s, over ssh): its next boot, and that one alone, from the network, on
# the NIC cim knows it by. Nothing in the boot order changes: UEFI's BootNext is used once.
#   sh -s <mac> check   the node is the one meant and has a PXE entry for that NIC: prints it
#   sh -s <mac> go      BootNext set to it, then a reboot (after this session ends)
# Exits 65 this is another machine, 69 no efibootmgr, 78 not UEFI or no entry.
set -eu
mac="$(printf '%s' "$1" | tr 'A-F' 'a-f')"
PATH="$PATH:/usr/sbin:/sbin"
grep -qix "$mac" ${CIM_SYS:-/sys}/class/net/*/address || { echo "no NIC here has the MAC $mac: this is another machine" >&2; exit 65; }
[ -d "${CIM_SYS:-/sys}/firmware/efi" ] || { echo "it did not boot by UEFI: set its boot order by hand" >&2; exit 78; }
command -v efibootmgr >/dev/null || { echo "it has no efibootmgr: apt-get install efibootmgr" >&2; exit 69; }
hex="$(printf '%s' "$mac" | tr -d :)"
# "Boot0003* UEFI: PXE IPv4 ...  PciRoot(0x0)/Pci(0x1c,0x0)/Pci(0x0,0x0)/MAC(b0416f1266f1,0)/IPv4(...)":
# IPv4 PXE on that NIC, not IPv6 nor HTTP boot (Uri)
entry="$(efibootmgr -v | grep -i "MAC($hex,[^)]*)/IPv4(" | grep -vi '/Uri(' | sed -n 's/^Boot\([0-9A-Fa-f]\{4\}\).*/\1/p' | head -n 1)"
[ -n "$entry" ] || { echo "its firmware lists no IPv4 PXE entry for $mac: turn network boot on in its BIOS (efibootmgr -v shows the entries)" >&2; exit 78; }
echo "Boot$entry"
[ "$2" = go ] || exit 0
efibootmgr -q --bootnext "$entry"
nohup sh -c 'sleep 2; systemctl reboot' >/dev/null 2>&1 &
