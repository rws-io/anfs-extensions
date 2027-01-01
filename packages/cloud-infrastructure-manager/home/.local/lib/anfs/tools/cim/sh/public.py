"""A site's public addresses (cim network address): who has which, which VM each goes to, and what
is open on it; and the table the site's router looks in, made from that. The standard library only.

  public.py <command> [argument...]      the request (sh/public.sh's cim_public_request) in $REQUEST,
                                         the state's file in $STATE

  check                       what is wrong with public_block and public_host, a line; nothing when right
  list                        a row an address, its fields separated by $US
  allocate <owner> <name> <address> <pool>    an address of the block, of a pool, or the one given
                              ("" for either: cim's choice): prints it, and new or kept
  owned <owner> <name>        the address, and the VM's it goes to (- none)
  detach <owner> <name>       it goes to nobody, nothing is open on it; the owner keeps it
  release <owner> <name>      it is nobody's
  set <owner> < JSON          all the owner has: {"addresses": {<name>: {"to": <a VM's private address>,
                              "open": [{"protocol": "tcp|udp|icmp", "port": 443 | "8000-8100",
                              "from": [<network>...]}]}}}. An address of the owner's not named goes to
                              nobody; one that is not the owner's yet is refused (allocate it first)
  table                       the router's table, as nft reads it
  compare < TEXT              what nft lists of a member's sets, against the table in $TABLE: 65 and what
                              differs, a line a set
  probes                      what to ask from outside: <address> silent, of one that is for no VM;
                              <address> <VM> <port>, of one with a TCP port open to everybody
  vip, block                  the routers' shared address; the block's addresses, a line each

A refusal is 65 and a line on stderr. The state is changed whole (a new file in the old one's
place) or not at all. Nothing a tenant wrote is ever a rule, or a word nft would look up: each
address and port is read here and written again, and is an element of a set.
"""
import hashlib
import ipaddress
import json
import os
import re
import sys
import tempfile
import time

NAME = re.compile(r"[a-z][a-z0-9-]{0,62}\Z")
ANY = ipaddress.ip_network("0.0.0.0/0")


class No(Exception):
    """What is refused, in a person's words."""


def network(text, what):
    """An IPv4 network by its first address (an address alone is one of one)."""
    try:
        return ipaddress.IPv4Network(text if isinstance(text, str) else "")
    except ValueError:
        pass
    try:
        near = ipaddress.IPv4Network(text, strict=False)
    except (ValueError, TypeError):
        raise No(f"{what}: {json.dumps(text)} is not an IPv4 network, e.g. 172.31.3.0/24") from None
    raise No(f"{what}: {text} is not a network's first address: {near}")


def address(text, what):
    try:
        return ipaddress.IPv4Address(text if isinstance(text, str) else "")
    except ValueError:
        raise No(f"{what}: {json.dumps(text)} is not an IPv4 address") from None


# --- What the site declares ---------------------------------------------------------------------

def pools(req):
    """The block's two pools, by name (public_pools), {} when it is not split."""
    return {n: ipaddress.IPv4Network(c) for n, c in req["pools"].items()}


def check_pools(req, block):
    want = req["pools"]
    if not want:
        return
    if not isinstance(want, dict) or set(want) != {"dynamic", "static"}:
        raise No("public_pools: both of them, {dynamic: <network>, static: <network>}")
    got = {n: network(c, f"public_pools: {n}") for n, c in want.items()}
    for n, p in got.items():
        if not p.subnet_of(block):
            raise No(f"public_pools: {n} ({p}) is not in public_block ({block})")
    if got["dynamic"].overlaps(got["static"]):
        raise No("public_pools: dynamic and static overlap")
    if sum(p.num_addresses for p in got.values()) != block.num_addresses:
        raise No(f"public_pools: {got['dynamic']} and {got['static']} are not all of {block}: an address of neither would be nobody's to have")


def derive(req):
    """The site's own address (its storage's), the routers' shared address, and each leg's network and the addresses in it that are the
    routers' own, as the router kind makes them (kinds/router/main.tf)."""
    lan, routing = ipaddress.IPv4Network(req["lan"], strict=False), req.get("routing")
    req["vip"] = str(lan.network_address + routing[0]) if routing else ""
    entry, req["legs"] = req.get("entry") or {}, {}
    req["storage_at"] = (entry.get("storage") or {}).get("address", "")
    members = [int(m[1]) for m in (re.search(r"([0-9]+)$", n) for n in entry.get("members") or {}) if m]
    for g in entry.get("legs") or []:
        first = ipaddress.IPv4Network(g["cidr"], strict=False).network_address
        req["legs"][g["name"]] = {"cidr": str(ipaddress.IPv4Network(g["cidr"], strict=False)),
                                  "routers": [str(first + g["vip"])] + [str(first + g["first"] + m - 1) for m in members]}
    return req


def check(req):
    if not req["block"]:
        raise No("public_host or public_pools without public_block: the addresses it passes in, e.g. public_block: 172.31.1.160/29")
    block = network(req["block"], "public_block")
    if block.prefixlen < 24:
        raise No(f"public_block: {block} is more than 256 addresses")
    check_pools(req, block)
    lan = ipaddress.IPv4Network(req["lan"], strict=False)
    for what, net in (("tenant_supernet", req["supernet"]), ("storage_cidr", req["storage"])):
        if net and block.overlaps(ipaddress.IPv4Network(net, strict=False)):
            raise No(f"public_block: {block} is in {what} ({net})")
    host = req["host"]
    if host:
        if host not in req["hosts"]:
            raise No(f"public_host: {host} is not in hosts.yml")
        if req["hosts"][host] != "debian":
            raise No(f"public_host: {host} is os {req['hosts'][host]}, and the host a nested lab runs on is os debian")
        if block.overlaps(lan):
            raise No(f"public_block: {block} is on the lab's own LAN ({lan}), and public_host passes it in from outside it")
    elif block.overlaps(lan):
        first, last = (req["exposed"] or [1, 0])[:2]
        if not all(first <= int(a) - int(lan.network_address) <= last for a in block):
            raise No(f"public_block: {block} is on the LAN, and not all of it in ip_blocks' exposed"
                     + (f" (.{first} to .{last})" if req["exposed"] else ", which the site has not"))
    if len(req["routers"]) > 1:
        raise No(f"public_block: one router serves it, and network.yml has {len(req['routers'])} of kind router ({', '.join(req['routers'])})")
    at = ((req.get("entry") or {}).get("storage") or {}).get("address")
    if at:
        if address(at, "the router's storage: address") not in network(req["pools"]["static"], "public_pools") if req["pools"] else \
                address(at, "the router's storage: address") not in block:
            raise No(f"the router's storage: {at} is not in " + (f"the static pool ({req['pools']['static']})" if req["pools"] else f"public_block ({block})"))
        e = load()["addresses"].get(at)
        if e:
            raise No(f"the router's storage: {at} is {e['owner']}'s {e['name']}: another, or that one released first")
    if not req["routing"]:
        raise No("public_block: the site has no routing block (ip_blocks.routing): the routers' shared address is its first")


# --- The state ----------------------------------------------------------------------------------

def load():
    try:
        with open(os.environ["STATE"]) as f:
            state = json.load(f)
    except FileNotFoundError:
        state = {}
    return {"addresses": state.get("addresses", {}), "released": state.get("released", {})}


def save(state):
    path = os.environ["STATE"]
    os.makedirs(os.path.dirname(path), exist_ok=True)
    fd, new = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".public.")
    try:
        with os.fdopen(fd, "w") as f:
            json.dump(state, f, indent=2, sort_keys=True)
            f.write("\n")
            f.flush()
            os.fsync(f.fileno())
        os.replace(new, path)
    except BaseException:
        os.unlink(new)
        raise


def leg(req, owner):
    if owner not in req["legs"]:
        raise No(f"{owner} has no leg in the router's entry (network.yml), so no network a public address could go to;"
                 f" the legs: {', '.join(req['legs']) or 'none'}")
    return req["legs"][owner]


def find(state, owner, name):
    for a, e in state["addresses"].items():
        if (e["owner"], e["name"]) == (owner, name):
            return a
    return None


def owned(state, owner, name):
    a = find(state, owner, name)
    if a is None:
        have = sorted(e["name"] for e in state["addresses"].values() if e["owner"] == owner)
        raise No(f"{owner} has no public address {name}; it has: {', '.join(have) or 'none'}")
    return a


def allocate(req, state, owner, name, want="", pool=""):
    leg(req, owner)
    if not NAME.match(name):
        raise No(f"{name!r} is not an address's name: lowercase letters, digits and -, a letter first")
    split = pools(req)
    if pool and not split:
        raise No("--pool: the site's public block is not split (public_pools)")
    if pool and pool not in split:
        raise No(f"--pool: {pool} is not dynamic or static")
    # an address asked for by name is one to keep: static, unless said
    pool = pool or ("static" if split and not want else "")
    block = [str(a) for a in (split[pool] if pool else ipaddress.IPv4Network(req["block"])) if str(a) != req["storage_at"]]
    has = find(state, owner, name)
    if has is not None:
        if want and want != has:
            raise No(f"{owner}'s {name} is {has} already, not {want}: release it first")
        if has not in block:
            raise No(f"{owner}'s {name} is {has} already, and not {pool}: release it first, or another name")
        return has, "kept"
    if want:
        want = str(address(want, "--address"))
        if want not in block:
            raise No(f"{want} is not in the site's " + (f"{pool} pool ({split[pool]})" if pool else f"public block ({req['block']})"))
        if want in state["addresses"]:
            raise No(f"{want} is another's")  # whose is not the caller's to know
        got = want
    else:
        free = [a for a in block if a not in state["addresses"]]
        if not free:
            raise No(f"no {pool or 'public'} address is free: all {len(block)} of {split[pool] if pool else req['block']} are given out")
        # one never given out, else the one given back longest ago: an old DNS name does not at once
        # point at somebody new
        got = min(free, key=lambda a: (state["released"].get(a, 0), block.index(a)))
    state["addresses"][got] = {"owner": owner, "name": name, "to": None, "open": []}
    state["released"].pop(got, None)
    return got, "new"


def port(value, what):
    m = re.fullmatch(r"([0-9]{1,5})(?:-([0-9]{1,5}))?", str(value)) if isinstance(value, (int, str)) and not isinstance(value, bool) else None
    lo, hi = (int(m[1]), int(m[2] or m[1])) if m else (0, 0)
    if not 1 <= lo <= hi <= 65535:
        raise No(f"{what}: port {json.dumps(value)} is not a port (443) or a range (8000-8100)")
    return lo, hi


def rule(r, what):
    if not isinstance(r, dict) or set(r) - {"protocol", "port", "from"}:
        raise No(f"{what}: {{protocol, port, from}}, not {json.dumps(r)}")
    proto, out = r.get("protocol"), {"protocol": r.get("protocol")}
    if proto not in ("tcp", "udp", "icmp"):
        raise No(f"{what}: protocol {json.dumps(proto)} is not tcp, udp or icmp")
    if proto == "icmp":
        if r.get("port") is not None:
            raise No(f"{what}: icmp (ping) has no port")
    else:
        lo, hi = port(r.get("port"), what)
        out["port"] = lo if lo == hi else f"{lo}-{hi}"
    if not isinstance(r.get("from"), list) or not r["from"]:
        raise No(f'{what}: from says who may, a list of networks; everybody is ["0.0.0.0/0"]')
    out["from"] = [str(network(n, f"{what}: from")) for n in r["from"]]
    return out


def put(req, state, owner, want):
    """Every address of the owner's as <want> says."""
    net = leg(req, owner)
    if not isinstance(want, dict) or set(want) != {"addresses"} or not isinstance(want["addresses"], dict):
        raise No('all the owner has, as one JSON object: {"addresses": {<name>: {"to": ..., "open": [...]}}}')
    for a in state["addresses"].values():
        if a["owner"] == owner:
            a.update(to=None, open=[])
    cidr, routers = ipaddress.IPv4Network(net["cidr"]), set(net["routers"])
    for name, e in want["addresses"].items():
        a = owned(state, owner, name)
        if not isinstance(e, dict) or set(e) - {"to", "open"}:
            raise No(f"{name}: {{to, open}}, not {json.dumps(e)}")
        rules = e.get("open") or []
        if not isinstance(rules, list):
            raise No(f"{name}: open is a list of rules")
        to = None
        if e.get("to") is not None:
            ip = address(e["to"], f"{name}: to")
            if ip not in cidr or ip in (cidr.network_address, cidr.broadcast_address):
                raise No(f"{name}: {ip} is not a VM's address in {owner}'s network ({cidr})")
            if str(ip) in routers:
                raise No(f"{name}: {ip} is the routers' own in {owner}'s network")
            to = str(ip)
            if any(o["to"] == to for o in state["addresses"].values()):
                raise No(f"{name}: {to} has a public address already, and a VM has one at most")
        state["addresses"][a].update(to=to, open=[rule(r, f"{name}: open[{i}]") for i, r in enumerate(rules)])


# --- The router's table ---------------------------------------------------------------------------

def live(req, state):
    """The addresses that go to a VM: in the block, and the VM's in a leg its owner has still."""
    out, block = {}, ipaddress.IPv4Network(req["block"])
    for a, e in sorted(state["addresses"].items(), key=lambda i: ipaddress.IPv4Address(i[0])):
        net = req["legs"].get(e["owner"])
        if (e["to"] and net and ipaddress.IPv4Address(a) in block and e["to"] not in net["routers"]
                and ipaddress.IPv4Address(e["to"]) in ipaddress.IPv4Network(net["cidr"])):
            out[a] = e
    return out


def sources(req, going, nets):
    """The networks a rule lets in, as the router sees a caller: where it checks, a VM of this site
    still has its private address. So a public address in them brings the VM that has it, and the routers'
    shared one the tenants' VMs without one."""
    nets = [ipaddress.IPv4Network(n) for n in nets]
    if ANY in nets:
        return [ANY]
    more = [ipaddress.IPv4Network(e["to"]) for a, e in going.items() if any(ipaddress.IPv4Address(a) in n for n in nets)]
    if any(ipaddress.IPv4Address(req["vip"]) in n for n in nets):
        behind = [ipaddress.IPv4Network(g["cidr"]) for g in req["legs"].values()]
        for e in going.values():
            vm = ipaddress.IPv4Network(e["to"])
            behind = [p for n in behind for p in (n.address_exclude(vm) if vm.subnet_of(n) else [n])]
        more += behind
    return list(ipaddress.collapse_addresses(nets + more))


def ports(rules):
    """[(lo, hi, networks)] with no two overlapping: nft refuses a set whose elements overlap, and two
    rules of a tenant's may (8000-8100 and 8080)."""
    edges = sorted({lo for lo, _, _ in rules} | {hi + 1 for _, hi, _ in rules})
    out = []
    for lo, end in zip(edges, edges[1:]):
        nets = [n for a, b, ns in rules if a <= lo <= b for n in ns]
        nets = list(ipaddress.collapse_addresses(nets))
        if not nets:
            continue
        if out and out[-1][1] == lo - 1 and out[-1][2] == nets:
            out[-1] = (out[-1][0], end - 1, nets)
        else:
            out.append((lo, end - 1, nets))
    return out


def table(req, state):
    going = live(req, state)
    opened, ping, heads = [], [], []
    for a, e in going.items():
        mine = []
        for proto in ("tcp", "udp"):
            rules = [(*port(r["port"], a), sources(req, going, r["from"])) for r in e["open"] if r["protocol"] == proto]
            mine += [f"{e['to']} . {proto} . {lo if lo == hi else f'{lo}-{hi}'} . {n}" for lo, hi, nets in ports(rules) for n in nets]
        pings = [n for r in e["open"] if r["protocol"] == "icmp" for n in sources(req, going, r["from"])]
        pinged = [f"{e['to']} . {n}" for n in ipaddress.collapse_addresses(pings)]
        opened += mine
        ping += pinged
        # what the member compares, to end the connections of an address that changed
        heads.append(f"# address {a} {e['to']} {hashlib.sha256(chr(10).join(mine + ['ping'] + pinged).encode()).hexdigest()[:16]}")
    out = [f"# Made by cim ({req['site']}): the public addresses, the VM each goes to, and what is open on it.",
           "# Loaded whole or not at all; never edited here (cim network address)."] + heads
    out += ["flush map ip nat public_in", "flush map ip nat public_out", "flush set inet filter public_pair", "flush set inet filter public_open", "flush set inet filter public_ping"]
    for kind, name, elements in (("ip nat", "public_in", [f"{a} : {e['to']}" for a, e in going.items()]),
                                 ("ip nat", "public_out", [f"{e['to']} : {a}" for a, e in going.items()]),
                                 ("inet filter", "public_pair", [f"{a} . {e['to']}" for a, e in going.items()]),
                                 ("inet filter", "public_open", opened), ("inet filter", "public_ping", ping)):
        if elements:
            out.append(f"add element {kind} {name} {{ " + ",\n  ".join(elements) + " }")
    # the member loads nothing without this line: a table cut short on its way is not one
    return "\n".join(out + ["# cim: the end"])


def elements(text):
    """{set's name: its elements} of what `nft list` prints, or of the table's own add lines: an
    address alone is written with or without its /32."""
    out = {}
    for name, body in re.findall(r"(?:map|set|nat|filter) (public_(?:in|out|pair|open|ping)) \{(.*?)\}(?=\s*(?:\}|\n|$))", text, re.S):
        listed = re.search(r"elements = \{(.*)", body + "}", re.S)
        if "elements" in body or "type " not in body:
            body = listed[1] if listed else body
            out.setdefault(name, set()).update(
                " ".join(e.split()).replace("/32", "") for e in body.replace("}", "").split(",") if e.strip())
        else:
            out.setdefault(name, set())
    return out


def compare(want, has):
    want, has, said = elements(want), elements(has), []
    for name in ("public_in", "public_out", "public_pair", "public_open", "public_ping"):
        w, h = want.get(name, set()), has.get(name)
        if h is None:
            said.append(f"{name} is not there")
        elif w != h:
            said.append(f"{name}: " + ", ".join([f"{e} is missing" for e in sorted(w - h)] + [f"{e} is not cim's" for e in sorted(h - w)]))
    if said:
        raise No("\n".join(said))


def probes(req, state):
    going = live(req, state)
    for a in (str(a) for a in ipaddress.IPv4Network(req["block"])):
        if a not in going and a != req["storage_at"]:
            yield f"{a} silent"
            break
    for a, e in going.items():
        for r in e["open"]:
            if r["protocol"] == "tcp" and "0.0.0.0/0" in r["from"]:
                yield f"{a} {e['to']} {str(r['port']).split('-')[0]}"
                return


def rows(req, state):
    going = live(req, state)
    block = [str(a) for a in ipaddress.IPv4Network(req["block"])]
    split = pools(req)
    in_pool = lambda a: next((n for n, p in split.items() if ipaddress.IPv4Address(a) in p), "")
    for a in block + sorted(set(state["addresses"]) - set(block)):
        e = state["addresses"].get(a)
        if a == req["storage_at"]:
            yield a, "site", in_pool(a), "", "storage", (req["entry"]["storage"].get("to") or ""), "tcp/443<-0.0.0.0/0"
            continue
        if e is None:
            yield a, "free", in_pool(a), "", "", "", ""
            continue
        status = "attached" if a in going else "closed" if e["to"] else "held"
        # a list of the table's is of words, so a rule is one: tcp/443<-0.0.0.0/0
        said = [r["protocol"] + (f"/{r['port']}" if "port" in r else "") + "<-" + ",".join(r["from"]) for r in e["open"]]
        yield a, status, in_pool(a), e["owner"], e["name"], e["to"] or "", " ".join(said)


def main(argv):
    cmd, args = argv[0], argv[1:]
    req = json.loads(os.environ["REQUEST"])
    if cmd == "check":
        return check(req)
    req, state = derive(req), load()
    if cmd == "list":
        for r in rows(req, state):
            print(os.environ["US"].join(r))
    elif cmd == "allocate":
        got, how = allocate(req, state, *args)
        if how == "new":
            save(state)
        print(got, how)
    elif cmd == "owned":
        a = owned(state, *args)
        print(a, state["addresses"][a]["to"] or "-")
    elif cmd == "detach":
        state["addresses"][owned(state, *args)].update(to=None, open=[])
        save(state)
    elif cmd == "release":
        a = owned(state, *args)
        del state["addresses"][a]
        state["released"][a] = int(time.time())
        save(state)
        print(a)
    elif cmd == "set":
        try:
            want = json.load(sys.stdin)
        except ValueError as e:
            raise No(f"standard input is not JSON: {e}") from None
        put(req, state, args[0], want)
        table(req, state)  # what cannot be made is refused before it is kept
        save(state)
    elif cmd == "compare":
        compare(os.environ["TABLE"], sys.stdin.read())
    elif cmd == "probes":
        for line in probes(req, state):
            print(line)
    elif cmd == "vip":
        print(req["vip"])
    elif cmd == "block":
        for a in ipaddress.IPv4Network(req["block"]):
            print(a)
    elif cmd == "table":
        print(table(req, state))
    else:
        raise No(f"no command {cmd}")


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except No as e:
        print(e, file=sys.stderr)
        sys.exit(65)
