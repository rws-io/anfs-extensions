"""address role: a host's further addresses (hosts.yml's further_ips), read and checked.

further_ips is a list of IPv4 addresses, each /32 unless it says its prefix. What is wrong with any is
said of all at once, and then nothing is changed.
"""

import ipaddress
import re


def _ip(value):
    """The address in "172.31.1.13/32" or "172.31.1.13", or None"""
    try:
        return ipaddress.IPv4Address(str(value or "").split("/")[0].strip())
    except ValueError:
        return None


def _pool(value):
    """A DHCP pool "a-b" as (a, b), or None"""
    ends = [_ip(end) for end in str(value or "").split("-")]
    return ends if len(ends) == 2 and all(ends) else None


def _itself(host, other):
    """Whether what the discovery saw as <other> is <host>: by its MAC, or with none (only the machine
    that scans answers without one)"""
    mac = str(other.get("discovered_mac") or "").upper()
    if not mac:
        return bool(host.get("discovered_local"))
    return mac == str(host.get("mac_address") or "").upper()


def address_further(declared, host, others, lan_cidr, taken, pool=None):
    """{addresses: ["172.31.1.13/32", ...], problems: [...]}

    host is the host's own variables, others those of every other host and device; taken {what it is:
    address} of the LAN's own; pool the DHCP pool, "first-last".
    """
    if declared in (None, ""):
        declared = []
    if isinstance(declared, (str, bytes, dict)) or not hasattr(declared, "__iter__"):
        return {"addresses": [], "problems": ["it is a list: [172.31.1.13]"]}
    lan = ipaddress.ip_network(str(lan_cidr), strict=False)
    dhcp = _pool(pool)
    addresses, problems, seen = [], [], set()
    for entry in declared:
        text = str(entry).strip()
        found = re.fullmatch(r"([0-9.]+)(?:/([0-9]{1,2}))?", text)
        ip = _ip(text) if found else None
        if ip is None:
            problems.append("%s is not an IPv4 address" % (text or "an empty entry"))
            continue
        prefix = int(found.group(2) or 32)
        if not lan.prefixlen <= prefix <= 32:
            problems.append("%s: its prefix is from the LAN's, /%d, to /32" % (text, lan.prefixlen))
        if ip not in lan or ip in (lan.network_address, lan.broadcast_address):
            problems.append("%s is no address for a host in the LAN %s" % (ip, lan))
        if dhcp and dhcp[0] <= ip <= dhcp[1]:
            problems.append("%s is in the DHCP pool %s" % (ip, pool))
        if ip in seen:
            problems.append("%s is there twice" % ip)
        seen.add(ip)
        if ip == _ip(host.get("target_ip")):
            problems.append("%s is its target_ip, which it has" % ip)
        for what, address in taken.items():
            if ip == _ip(address):
                problems.append("%s is %s" % (ip, what))
        for other in others:
            name = other.get("inventory_hostname")
            further = other.get("further_ips") or []
            further = [further] if isinstance(further, str) else further
            if ip == _ip(other.get("target_ip")) or ip in [_ip(f) for f in further]:
                problems.append("%s is %s's (hosts.yml)" % (ip, name))
            elif ip == _ip(other.get("ansible_host")) and not _itself(host, other):
                problems.append("%s is in use by %s (cim device list)" % (ip, name))
        addresses.append("%s/%d" % (ip, prefix))
    return {"addresses": addresses, "problems": problems}


class FilterModule:
    def filters(self):
        return {"address_further": address_further}
