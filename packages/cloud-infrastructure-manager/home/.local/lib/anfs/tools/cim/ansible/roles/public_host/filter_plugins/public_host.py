# The public_host role's filters. Plain Python, no Ansible import, so cim's tests run it on its own.
#
#   public_host_paths(addrs, routes, lan)
#       addrs: `ip -j -4 addr show`; routes: `ip -j -4 route show default`; lan: the lab's LAN.
#       {card: the interface of the host's default route, bridge: the one with an address in the lab's
#       LAN}, each "" when there is none
#   public_host_unit(interface)
#       its device unit, as systemd names it: sys-subsystem-net-devices-pmm\x2dpve_mgmt.device
#   public_host_addresses(block)
#       every address of the block: on the LAN they are ordinary ones, the first and the last too
#   public_host_vip(lan, block)
#       the routers' shared address: the lab's LAN and its routing block [first, last]
import ipaddress
import json


def _load(value):
    return json.loads(value) if isinstance(value, str) else value


def public_host_paths(addrs, routes, lan):
    net = ipaddress.ip_network(lan, strict=False)
    routes = sorted((r for r in _load(routes or "[]") if r.get("dev")), key=lambda r: r.get("metric", 0))
    bridge = [i["ifname"] for i in _load(addrs or "[]")
              for a in i.get("addr_info", []) if a.get("local") and ipaddress.ip_address(a["local"]) in net]
    return {"card": routes[0]["dev"] if routes else "", "bridge": bridge[0] if bridge else ""}


def public_host_unit(interface):
    ok = lambda b: chr(b).isascii() and (chr(b).isalnum() or chr(b) in ":_.")
    return "sys-subsystem-net-devices-" + "".join(chr(b) if ok(b) else "\\x%02x" % b for b in interface.encode()) + ".device"


def public_host_addresses(block):
    return [str(a) for a in ipaddress.ip_network(block)]


def public_host_vip(lan, block):
    return str(ipaddress.ip_network(lan, strict=False).network_address + int(block[0]))


class FilterModule:
    def filters(self):
        return {f.__name__: f for f in (public_host_paths, public_host_unit, public_host_addresses, public_host_vip)}
