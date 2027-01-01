# The pcm-dnsmasq kind's filters: the site's names from its inventory, and dnsmasq's config for
# them. Plain Python, no Ansible import, so cim's tests run it on its own (tests/cim.bats).
#
#   dnsmasq_records(site, entries)   site: site.json (play.sh: domain, lan, ip_blocks, hosts);
#                                    entries: entries.json (play.sh, this kind alone: services,
#                                    network, lan_hosts). {records: [[fqdn, address, from]...],
#                                    notes: [...]}, in this order, the first of a name winning:
#                                      1. each host in hosts.yml with a target_ip: <name>.<domain>
#                                      2. each VM a network entry put on the LAN (its lan_hosts:
#                                         router1, router2)
#                                      3. each router (kind router or vyos) in network.yml: <entry>
#                                         at the shared address (the routing block's first)
#                                      4. each service in services.yml with an address of its own:
#                                         listen: (a pcm-* kind's default: its host's target_ip),
#                                         else address: (truenas); <entry> and each of its names:
#                                    A name given twice with another address is a note, the first kept.
#   dnsmasq_public(entry, entries)   the public zone (the entry's public:), checked: {zone, blocks: [cidr...],
#                                    services: {name: address}, checks: [[fqdn, address, from]...],
#                                    absent, problems: [...]}; {} when the entry has none. checks is what
#                                    a run asks (each block's first and last address, each service, and a
#                                    name under it), absent a name of the zone that is not there
#   dnsmasq_conf(records, listen, upstream, domain, public)
#                                    cim.conf's text: dnsmasq bound to listen alone, forwarding to
#                                    upstream (none: every other name is REFUSED), the domain local (a name
#                                    not in it: NXDOMAIN), and the public zone, local too

import ipaddress
import re

LABEL = re.compile(r"^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$")


def _fqdn(name, domain):
    """<name>.<domain> for a label, the name itself when it is already in the domain; None else"""
    name = str(name or "").strip().rstrip(".").lower()
    domain = str(domain or "").strip().rstrip(".").lower()
    if LABEL.match(name):
        return "%s.%s" % (name, domain)
    if name.endswith("." + domain) and all(LABEL.match(p) for p in name.split(".")):
        return name
    return None


def _ipv4(a):
    try:
        return str(ipaddress.IPv4Address(str(a).strip()))
    except (ipaddress.AddressValueError, ValueError):
        return None


def _shared(site):
    """The routing block's first address on the LAN (a router's shared address), or None"""
    block = (site.get("ip_blocks") or {}).get("routing") or []
    cidr = (site.get("lan") or {}).get("cidr")
    if not block or not cidr:
        return None
    try:
        net = ipaddress.IPv4Network(str(cidr), strict=False)
        return str(net.network_address + int(block[0]))
    except (ValueError, TypeError):
        return None


def dnsmasq_records(site, entries):
    site = site or {}
    entries = entries or {}
    domain = str(site.get("domain") or "")
    hosts = site.get("hosts") or {}
    seen = {}
    records, notes = [], []

    def add(name, address, origin):
        fqdn = _fqdn(name, domain)
        ip = _ipv4(address)
        if fqdn is None or ip is None:
            notes.append("%s: %s -> %s is not a name and an IPv4 address dnsmasq can serve: left out" % (origin, name, address))
            return
        if fqdn in seen:
            if seen[fqdn][0] != ip:
                notes.append("%s: %s -> %s left out: %s already names %s (%s)" % (origin, fqdn, ip, fqdn, seen[fqdn][0], seen[fqdn][1]))
            return
        seen[fqdn] = (ip, origin)
        records.append([fqdn, ip, origin])

    for name in sorted(hosts):
        add(name, hosts[name], "hosts.yml")
    for h in sorted(entries.get("lan_hosts") or [], key=lambda h: h.get("name", "")):
        if h.get("address"):
            add(h.get("name"), h.get("address"), "network %s" % h.get("entry", "?"))
    shared = _shared(site)
    network = entries.get("network") or {}
    for name in sorted(network):
        e = network[name] or {}
        if e.get("kind") in ("router", "vyos") and shared:
            add(name, shared, "network %s (its shared address)" % name)
    services = entries.get("services") or {}
    for name in sorted(services):
        e = services[name] or {}
        kind = str(e.get("kind") or "")
        address = e.get("listen") or (hosts.get(e.get("host")) if kind.startswith("pcm-") else None) or e.get("address")
        if not address:
            continue
        for n in [name] + list(e.get("names") or []):
            add(n, address, "service %s" % name)
    return {"records": records, "notes": notes}


def _zone(name):
    """A domain of two labels or more, lower case, no dot at its end; None else"""
    name = str(name or "").strip().rstrip(".").lower()
    labels = name.split(".")
    return name if len(labels) > 1 and len(name) <= 190 and all(LABEL.match(p) for p in labels) else None


def _compute(address, zone):
    return "ip-%s.compute.%s" % (str(address).replace(".", "-"), zone)


def dnsmasq_public(entry, entries):
    public = (entry or {}).get("public")
    if public is None:
        return {}
    if not isinstance(public, dict):
        return {"problems": ["public: is not a map (zone, blocks, services)"]}
    problems, checks, blocks, services = [], [], [], {}
    for key in sorted(set(public) - {"zone", "blocks", "services"}):
        problems.append("public.%s: not one of zone, blocks, services" % key)
    zone = _zone(public.get("zone"))
    if zone is None:
        problems.append("public.zone: %s is not a domain, e.g. sin.rws.example.com" % (public.get("zone") or "(none)"))
    wanted = public.get("blocks")
    if wanted is None:
        wanted = [b for b in [(entries or {}).get("public_block")] if b]
    nets = []
    for b in wanted if isinstance(wanted, list) else [wanted]:
        try:
            net = ipaddress.IPv4Network(str(b))
        except ValueError:
            problems.append("public.blocks: %s is not a network by its first address, e.g. 172.31.1.160/29" % b)
            continue
        if net.prefixlen < 24:
            problems.append("public.blocks: %s is more than 256 addresses" % net)
        for other in nets:
            if net.overlaps(other):
                problems.append("public.blocks: %s and %s overlap" % (other, net))
        nets.append(net)
        blocks.append(str(net))
        for a in sorted({net.network_address, net.broadcast_address}):
            checks.append([_compute(a, zone), str(a), "public %s" % net])
    given = public.get("services") or {}
    if not isinstance(given, dict):
        problems.append("public.services: is not a map (<name>: <address>)")
        given = {}
    for name in sorted(given, key=str):
        label, ip = str(name).lower(), _ipv4(given[name])
        if not LABEL.match(label) or label == "compute":
            problems.append("public.services: %s is not a name for one (one label, and not compute, the addresses')" % name)
        elif ip is None:
            problems.append("public.services.%s: %s is not an IPv4 address" % (name, given[name]))
        else:
            services[label] = ip
            checks += [["%s.%s" % (n, zone), ip, "public %s" % label] for n in (label, "cim-check.%s" % label)]
    if not blocks and not services and not problems:
        problems.append("public: has no blocks (the site declares no public_block) and no services")
    return {"zone": zone, "blocks": blocks, "services": services, "checks": checks,
            "absent": "cim-check.%s" % zone, "problems": problems}


def dnsmasq_conf(records, listen, upstream, domain, public=None):
    domain = str(domain).strip().rstrip(".")
    lines = [
        "# cim (kinds/pcm-dnsmasq): the site's DNS, its names from the inventory. Written by",
        "# cim service apply; an edit here is undone by the next apply.",
        "listen-address=%s" % listen,
        "bind-interfaces",
        "no-resolv",
        "no-hosts",
        "domain-needed",
        "domain=%s" % domain,
        "local=/%s/" % domain,
    ]
    lines += ["server=%s" % u for u in upstream or []]
    lines += ["host-record=%s,%s" % (r[0], r[1]) for r in records or []]
    if public:
        zone = public["zone"]
        lines += [
            "# the public zone: answered from here alone, never forwarded. A name for each address of a block,",
            "# and its reverse; a service's name and every name under it",
            "local=/%s/" % zone,
        ]
        lines += ["synth-domain=compute.%s,%s,ip-" % (zone, b) for b in public["blocks"]]
        for name, ip in sorted(public["services"].items()):
            # local= beside address=: without it an AAAA of the name is NXDOMAIN, and a resolver that keeps
            # that stops asking for its A
            lines += ["address=/%s.%s/%s" % (name, zone, ip), "local=/%s.%s/" % (name, zone)]
    return "\n".join(lines) + "\n"


class FilterModule(object):
    def filters(self):
        return {"dnsmasq_records": dnsmasq_records, "dnsmasq_conf": dnsmasq_conf, "dnsmasq_public": dnsmasq_public}
