"""A tenant's public addresses and what is open on them: the files' wish, what cim says is so, and
the steps from one to the other. The standard library only.

cim has the site's addresses, gives them out under one lock and writes the site's routers (cim
network address): ctm asks it, by its commands alone, and keeps no list of who has what. A tenant is the
owner there. Its static addresses have the names it gave them; an instance's dynamic one is dynamic-<instance>, a name
no static one may have.

  public.py rules < text           rules of text, a line each, as the file has them
  public.py pools < request.json   the site's pools: {"pools": [{pool, total, free}]}, [] with none
  public.py room  < request.json   {offered, free: of the dynamic ones, less those the file's new ones take}
  public.py take  < request.json   a static address, by "name": {"address": ..}
  public.py give  < request.json   every address in "names" closed and given back ("names" null: all it has)
  public.py plan  < request.json   what would change, below. Asks cim and changes nothing
  public.py undo  < request.json   "names" given back, taken by a begin for what did not come about
  public.py begin < request.json   before instances are touched: what goes is closed and given back, what
                                   is wanted is taken. A new instance's own is not open yet
  public.py end   < request.json   after: all as the files say
  public.py test  < request.json   {"checks": [[thing, ok|failed, detail]..]}

The request (sh/public.sh): {site, owner, file: <site>.yml's {instances, public_addresses,
security_groups}, at: {<instance>: <private address>} of those that are made or about to be,
new: [<instance>..] that are not there yet, start: [..] those started, gone: [..] that go or are made
again, tofu: <the plan's rows, sh/rows.py's: they say new and gone>, record, pending: <paths>, pid}.
new and start have to have the address they want; what is there already goes without when none is free.

The answer has error: {code, why, exit, done} when it failed: code locked (cim is at work: nothing done),
exhausted (no address free: nothing done), unavailable (the site has none), refused (nothing done),
unconfirmed (cim keeps it, and a router may not have it). Exit 1 then.

plan's: {offered, rows: <tofu's and its own, one text; an instance's own row says what its address does>,
without: [<instance> that wants one, and none is free], short: <new ones too many>, why, want, have}.

THE ORDER, for an apply and for all that is done at once: what is there no more is closed before the
instance goes, as its private address is given to another; a new one is opened after it is made. An
instance goes from one address to another in one step (cim network address set takes all a tenant has).

THE MARK (pending) is there from before the first change until the last one is confirmed: a run that ends in
between leaves it, and the next one gives the routers all of it again.
"""
import ipaddress
import json
import os
import re
import sys
import time

if __name__ == "__main__":
    # cim is asked; model.py takes the rules from here, and waits for nothing else
    import subprocess

DYNAMIC = "dynamic-"
RULE = "write <protocol>:<port>:<network>, e.g. tcp:443:0.0.0.0/0, udp:8000-8100:172.31.3.0/24 or icmp:0.0.0.0/0"
RULES = 50


class No(Exception):
    def __init__(self, code, why, status=1, done=False):
        super().__init__(why)
        self.code, self.status, self.done = code, status, done


# --- Rules ------------------------------------------------------------------------------------------

def network(text):
    """An IPv4 network by its first address; an address alone is one of one."""
    try:
        return str(ipaddress.IPv4Network(text if isinstance(text, str) else ""))
    except ValueError:
        pass
    try:
        near = ipaddress.IPv4Network(text, strict=False)
    except (ValueError, TypeError):
        raise ValueError(f"{json.dumps(text)} is not an IPv4 network, e.g. 172.31.3.0/24") from None
    raise ValueError(f"{text} is not a network's first address: {near}")


def rule(r):
    """A rule of a security group as the file has it, {protocol, port, from: [..]}, put one way;
    ValueError says what is wrong with it."""
    if not isinstance(r, dict) or set(r) - {"protocol", "port", "from"}:
        raise ValueError("a map: {protocol: tcp, port: 443, from: [0.0.0.0/0]}")
    proto, port, out = r.get("protocol"), r.get("port"), {"protocol": r.get("protocol")}
    if proto not in ("tcp", "udp", "icmp"):
        raise ValueError(f"protocol {json.dumps(proto)} is not tcp, udp or icmp")
    if proto == "icmp":
        if port is not None:
            raise ValueError("icmp (ping) has no port")
    else:
        m = re.fullmatch(r"([0-9]{1,5})(?:-([0-9]{1,5}))?", str(port)) if isinstance(port, (int, str)) and not isinstance(port, bool) else None
        lo, hi = (int(m[1]), int(m[2] or m[1])) if m else (0, 0)
        if not 1 <= lo <= hi <= 65535:
            raise ValueError(f"port {json.dumps(port)} is not a port (443) or a range (8000-8100)")
        out["port"] = lo if lo == hi else f"{lo}-{hi}"
    if not isinstance(r.get("from"), list) or not r["from"]:
        raise ValueError("from says who may, a list of networks; everybody is [0.0.0.0/0]")
    out["from"] = [network(n) for n in r["from"]]
    return out


def read(text):
    """A rule from its text, one network."""
    m = re.fullmatch(r"(tcp|udp):([0-9]+(?:-[0-9]+)?):([0-9./]+)|(icmp):([0-9./]+)", text)
    if not m:
        raise ValueError(f"{json.dumps(text)} is not a rule: {RULE}")
    port = {} if m[4] else {"port": int(m[2]) if m[2].isdigit() else m[2]}
    return rule({"protocol": m[1] or m[4], **port, "from": [m[3] or m[5]]})


def words(rules):
    """Rules as text, one network each, none twice."""
    return list(dict.fromkeys(":".join([r["protocol"], *([str(r["port"])] if "port" in r else []), n]) for r in rules for n in r["from"]))


# --- cim ----------------------------------------------------------------------------------------------

def cim(r, *args, given=None):
    """cim network address <args>, as (exit, stdout, its last words). One that finds another cim at
    work (an apply, or the timer giving the routers their table) is asked again for a while."""
    env = {k: v for k, v in os.environ.items() if k not in ("ANFS_JSON", "ANFS_VERBOSE", "ANFS_DEBUG", "ANFS_QUIET")}
    end = time.monotonic() + float(os.environ.get("_CTM_CIM_WAIT", "60"))
    while True:
        try:
            p = subprocess.run(["cim", "network", "address", *args, "--site", r["site"]], input=given or "", capture_output=True, text=True, env=env)
        except OSError as e:
            raise No("refused", f"cim does not run: {e.strerror}") from None
        said = [w.strip() for w in p.stderr.splitlines() if w.strip() and not w.startswith("next: ")]
        why = said[-1].removeprefix("cim: ") if said else f"cim network address {args[0]}: exit {p.returncode}"
        # 75 has changed nothing: another cim's turn, which ends; or no router is made, which waiting does not mend
        if p.returncode != 75 or "is not made yet" in why:
            return p.returncode, p.stdout, why
        if time.monotonic() > end:
            raise No("locked", why, 75)
        time.sleep(1)


class Site:
    """What cim says of the site's addresses. None of another owner's is kept, but that it is taken."""

    def __init__(self, r):
        rc, out, why = cim(r, "list", "--json")
        # cim before 0.18.0 has no such command (64), and a site that declares no block says so
        self.offered = rc == 0
        self.have, self.pools = {}, {}
        if rc != 0:
            if rc == 64 or "declares no public_block" in why:
                return
            raise No("refused", f"what public addresses {r['site']} has is not known: {why}")
        try:
            rows = json.loads(out)
            for a in rows:
                p = self.pools.setdefault(a.get("kind") or "any", [0, 0])
                p[0] += 1
                p[1] += a["status"] == "free"
                if a["status"] != "free" and a.get("owner") == r["owner"]:
                    self.have[a["name"]] = {"address": a["address"], "kind": a.get("kind") or "", "to": a.get("to") or None, "open": sorted({f"{o.split('<-')[0]}<-{n}" for o in a.get("open") or [] for n in o.split("<-")[1].split(",")})}
        except (ValueError, KeyError, TypeError, AttributeError, IndexError):
            raise No("refused", f"what cim says of {r['site']}'s public addresses does not read") from None

    def free(self, pool):
        return self.pools.get(pool, self.pools.get("any", [0, 0]))[1]

    def split(self):
        return "any" not in self.pools

    def table(self):
        return {n: (e["to"], tuple(e["open"])) for n, e in self.have.items() if e["to"]}


def no_leg(why):
    return "has no leg in the router" in why


def allocate(r, site, name, address=None):
    dynamic = name.startswith(DYNAMIC)
    more = ["--address", address] if address else ["--pool", "dynamic"] if dynamic and site.split() else []
    rc, _, why = cim(r, "allocate", r["owner"], name, *more)
    if rc == 0:
        return
    if "address is free" in why:
        raise No("exhausted", f"no {'dynamic' if dynamic else 'static'} public address is free at {r['site']}")
    raise No("refused" if not no_leg(why) else "leg", why if not address else f"{address}, which its file says is its {name}, is not to be had: {why}")


# --- What the files want --------------------------------------------------------------------------------

def wish(r):
    """{<name at cim>: {inst, to, open, address}}: every address the tenant is to have, and where it goes.
    An instance that is not made has none yet."""
    f, out, given = r["file"], {}, {}
    instances, groups = f.get("instances") or {}, f.get("security_groups") or {}
    for name, a in (f.get("public_addresses") or {}).items():
        inst = a.get("instance")
        out[name] = {"inst": None, "to": None, "open": [], "address": a.get("address")}
        if inst in instances and inst in r["at"]:
            given[inst] = name
    for inst, i in instances.items():
        if inst not in r["at"]:
            continue
        name = given.get(inst)
        if name is None:
            if not i.get("public_address") or i.get("state") == "stopped":
                continue
            name = DYNAMIC + inst
        rules = [rule(x) for g in i.get("security_groups") or [] for x in groups.get(g) or []]
        out[name] = {"inst": inst, "to": r["at"][inst], "open": rules, "address": out.get(name, {}).get("address")}
    return out


def opened(rules):
    """As cim's list says a rule: tcp/443<-0.0.0.0/0"""
    return sorted({p[0] + (f"/{p[1]}" if len(p) > 2 else "") + "<-" + p[-1] for p in (w.split(":") for w in words(rules))})


def table(want, have, but=()):
    """Those that go to an instance, of the addresses the tenant has."""
    return {n: (w["to"], tuple(opened(w["open"]))) for n, w in want.items() if w["to"] and n in have and w["inst"] not in but}


class Settle:
    def __init__(self, r, site):
        self.want, self.site = wish(r), site
        have, new, must = site.have, set(r["new"]), {*r["new"], *r["start"]}
        lack = [n for n in self.want if n not in have]
        self.back = [n for n in lack if not n.startswith(DYNAMIC)]
        lack = [n for n in lack if n.startswith(DYNAMIC)]
        self.spare = [n for n in have if n not in self.want]
        pool = "dynamic" if site.split() else "any"
        room = site.free(pool) - len(self.back) * (pool == "any")
        # what may be taken at once, before anything is given back
        self.room = room
        room += sum(1 for n in self.spare if have[n]["kind"] in ("dynamic", ""))
        first = [n for n in lack if self.want[n]["inst"] in must]
        self.short = max(0, len(first) - room)
        rest = [n for n in lack if n not in first]
        fits = max(0, room - len(first))
        self.take, self.without = first + rest[:fits], [self.want[n]["inst"] for n in rest[fits:]]
        for n in rest[fits:]:
            del self.want[n]
        self.but, self.must = new | set(r["gone"]), must

    def rows(self, r):
        """[[thing, change, detail]]"""
        have, rows, seen = self.site.have, [], set()
        for n in self.back:
            rows.append([f"static-address {n}", "create", f"{self.want[n]['address'] or 'one'}, as its file says"])
        for n in self.spare:
            if not n.startswith(DYNAMIC):
                rows.append([f"static-address {n}", "remove", f"{have[n]['address']} goes back to the pool: it is out of the file"])
        def called(n):
            at = (have.get(n) or {}).get("address") or (self.want.get(n) or {}).get("address")
            kind = "dynamic" if n.startswith(DYNAMIC) else f"the static {n}"
            return f"{at}, {kind}" if at else "a dynamic one" if kind == "dynamic" else kind
        for inst, at in sorted(r["at"].items()):
            now = next((n for n, e in have.items() if e["to"] == at), None)
            to = next((n for n, w in self.want.items() if w["inst"] == inst), None)
            is_, will = have[now]["open"] if now else [], opened(self.want[to]["open"]) if to else []
            open_ = "; open: " + ", ".join(words(self.want[to]["open"])) if will else "; nothing is open"
            if to is None:
                if now is None:
                    continue
                rows.append([f"public-address {inst}", "remove", f"{called(now)}, " + (
                    "goes back to the pool" if now.startswith(DYNAMIC) else "is on it no more")])
            elif now is None:
                rows.append([f"public-address {inst}", "create", called(to) + open_])
            elif now != to:
                rows.append([f"public-address {inst}", "update", f"{called(to)}, in the place of {called(now)}{open_}"])
            elif is_ != will:
                rows.append([f"public-address {inst}", "update", called(to) + open_ + (f"; was: {', '.join(was(is_))}" if is_ else "")])
            else:
                continue
            seen.add(inst)
        # one left behind
        for n in self.spare:
            if n.startswith(DYNAMIC) and n[len(DYNAMIC):] not in seen:
                rows.append([f"public-address {n[len(DYNAMIC):]}", "remove", f"{called(n)}, goes back to the pool"])
        if os.path.exists(r["pending"]) and not rows:
            rows.append(["public-addresses", "run", "given to the site's routers again: the last change was not confirmed"])
        return rows


def was(opened_):
    return [w.replace("/", ":", 1).replace("<-", ":") if "/" in w.split("<-")[0] else w.replace("<-", ":") for w in opened_]


# --- The steps -------------------------------------------------------------------------------------------

def quiet(r):
    """Whether nothing of the tenant's has to do with this, so that cim is not even asked: its file
    names no address, and it had none."""
    f = r["file"]
    return not (f.get("public_addresses") or any((i or {}).get("public_address") for i in (f.get("instances") or {}).values())
                or os.path.exists(r["pending"]) or recorded(r))


def recorded(r):
    try:
        with open(r["record"]) as f:
            return json.load(f)
    except (OSError, ValueError):
        return {}


def record(r, site):
    """What each instance has now, for ctm's lists, which ask nobody; and that there is something."""
    out = {}
    for n, e in sorted(site.have.items()):
        inst = next((i for i, at in r["at"].items() if at == e["to"]), None)
        if e["to"] and inst:
            out[inst] = {"address": e["address"], "kind": "dynamic" if n.startswith(DYNAMIC) else "static", "name": "" if n.startswith(DYNAMIC) else n}
    if site.have:
        write(r["record"], json.dumps({"instances": out, "names": sorted(site.have)}) + "\n")
    elif os.path.exists(r["record"]):
        os.remove(r["record"])


def write(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path + ".new", "w") as f:
        f.write(text)
        f.flush()
        os.fsync(f.fileno())
    os.replace(path + ".new", path)


def mark(r):
    if not os.path.exists(r["pending"]):
        write(r["pending"], f"{r['pid']}\n")


def unmark(r):
    if os.path.exists(r["pending"]):
        os.remove(r["pending"])


def put(r, site, want, to, spare=()):
    """All the tenant has, as <to> says: cim gives it to every router, whole or not at all."""
    said = {"addresses": {n: {"to": want[n]["to"], "open": want[n]["open"]} for n in to}}
    rc, _, why = cim(r, "set", r["owner"], given=json.dumps(said))
    if rc in (65, 75):
        # with no leg nothing goes in; what is given back next is closed by that
        if no_leg(why) and not to and set(site.table()) <= set(spare):
            return True
        raise No("refused", f"cim did not take it: {why}")
    if rc != 0:
        raise No("unconfirmed", why, done=True)
    return True


def begin(r):
    """What goes, closed and given back; what is wanted, taken. {taken: [<names>], leg: false when the
    routers have none for the tenant, so that nothing could be taken yet}"""
    out = {"taken": [], "leg": True}
    if quiet(r) or not (site := Site(r)).offered:
        return out
    s = Settle(r, site)
    if s.short:
        raise No("exhausted", exhausted(r, s))
    if not s.rows(r) and not s.take and not s.spare and table(s.want, site.have, s.but) == site.table():
        return out
    again = os.path.exists(r["pending"])
    changed = again
    mark(r)

    def get(names):
        for n in names:
            try:
                allocate(r, site, n, None if n.startswith(DYNAMIC) else s.want[n]["address"])
                out["taken"].append(n)
            except No as e:
                if e.code == "leg":
                    out["leg"] = False
                    return
                if e.code != "exhausted" or s.want[n]["inst"] in s.must:
                    raise

    try:
        early = [*s.back, *s.take] if len(s.take) <= s.room else s.back
        get(early)
        if out["taken"]:
            site = Site(r)
        to = table(s.want, site.have, s.but)
        if again or to != site.table():
            changed = put(r, site, s.want, to, s.spare)
        for n in s.spare:
            changed = True
            release(r, n)
        get([n for n in s.take if n not in early])
        record(r, Site(r))
    except No as e:
        if changed or e.done:
            raise e if e.done else No("unconfirmed", str(e), done=True) from None
        # nothing is changed: nor is anything kept
        undo(r, out["taken"])
        raise
    return out


def release(r, name):
    rc, _, why = cim(r, "release", r["owner"], name)
    if rc != 0:
        raise No("unconfirmed", f"a public address is not given back: {why}", done=True)


def undo(r, names):
    """What was just taken for something that did not come about, given back; then there is no mark."""
    try:
        for n in names:
            release(r, n)
    except No:
        return {}
    unmark(r)
    return {}


def end(r):
    if quiet(r) or not (site := Site(r)).offered:
        return {"without": []}
    s = Settle(r, site)
    to = table(s.want, site.have)
    if to != site.table():
        mark(r)
        put(r, site, s.want, to)
        site = Site(r)
    unmark(r)
    record(r, site)
    return {"without": sorted({*s.without, *(s.want[n]["inst"] for n in s.take)})}


def exhausted(r, s):
    n = s.short
    return (f"{n} dynamic public address{'es' * (n != 1)} too few {'are' if n != 1 else 'is'} free at {r['site']} for what is new" if len(r["new"]) > 1
            else f"no dynamic public address is free at {r['site']}")


def merged(r, rows):
    """tofu's rows and these, one text: what an instance's address does is said in the instance's own
    row when it has one."""
    out, mine = [], {x[0]: x for x in rows}
    for line in r["tofu"].splitlines():
        thing, change, detail = line.split("\t")
        kind, _, name = thing.partition(" ")
        if x := mine.pop(f"public-address {name}", None) if kind == "instance" else None:
            detail += "; public address " + x[2]
        out.append([thing, change, detail])
    return "\n".join("\t".join(x) for x in [*out, *mine.values()])


def plan(r):
    none = {"offered": False, "rows": r["tofu"], "without": [], "short": 0, "why": "", "want": {}, "have": {}}
    if quiet(r):
        return none
    site = Site(r)
    if not site.offered:
        return none
    s = Settle(r, site)
    return {"offered": True, "rows": merged(r, s.rows(r)), "without": s.without, "short": s.short, "why": exhausted(r, s) if s.short else "",
            "want": {n: [w["to"], opened(w["open"])] for n, w in sorted(s.want.items())},
            "have": {n: [e["address"], e["to"], e["open"]] for n, e in sorted(site.have.items())}}


def give(r):
    """The addresses named, or all there are, closed and given back."""
    if r["names"] is None and quiet(r):
        return {"given": []}
    site = Site(r)
    # those that go to an instance first: closing one gives the routers all of the table
    names = sorted((n for n in site.have if r["names"] is None or n in r["names"]), key=lambda n: not site.have[n]["to"])
    again = os.path.exists(r["pending"])
    if again and names and not site.have[names[0]]["to"]:
        # the last change was not confirmed: a router may have one of these open yet, and it is another's next
        rc, _, why = cim(r, "sync")
        if rc != 0:
            raise No("unconfirmed", why, done=True)
    if names:
        mark(r)
    try:
        for i, n in enumerate(names):
            release(r, n)
    except No as e:
        if e.code == "locked" and i > 0:
            raise No("unconfirmed", str(e), done=True) from None
        if e.code == "locked" and not again:
            unmark(r)
        raise
    # one given back says nothing of the others
    if r["names"] is None or not again:
        unmark(r)
    record(r, Site(r))
    return {"given": [site.have[n]["address"] for n in names]}


def take(r):
    site, n = Site(r), r["name"]
    if not site.offered:
        raise No("unavailable", f"{r['site']} has no public addresses")
    if n not in site.have:
        try:
            allocate(r, site, n)
        except No as e:
            raise No("refused", str(e)) if e.code == "leg" else e
        site = Site(r)
    if n not in site.have:
        raise No("refused", f"cim gave {n} and does not list it")
    record(r, site)
    return {"address": site.have[n]["address"]}


def pools(r):
    site = Site(r)
    return {"offered": site.offered, "pools": [{"pool": p, "total": site.pools[p][0], "free": site.pools[p][1]} for p in ("dynamic", "static", "any") if p in site.pools]}


def room(r):
    """Whether one more instance could have a dynamic address, those of the file not made yet first."""
    site, f = Site(r), r["file"]
    fixed = {a.get("instance") for a in (f.get("public_addresses") or {}).values()}
    waits = [n for n, i in (f.get("instances") or {}).items()
             if i.get("public_address") and i.get("state") != "stopped" and n not in fixed and n not in r["at"] and DYNAMIC + n not in site.have]
    return {"offered": site.offered, "free": max(0, site.free("dynamic") - len(waits))}


def test(r):
    if quiet(r):
        return {"checks": []}
    site = Site(r)
    if not site.offered:
        return {"checks": []}
    s, checks = Settle(r, site), []
    rows = s.rows(r)
    wrong = {x[0].split(" ")[-1] for x in rows}
    for n, w in s.want.items():
        if w["inst"] and w["inst"] not in wrong and n in site.have:
            checks.append([f"public-address {w['inst']}", "ok", site.have[n]["address"] + ("; open: " + ", ".join(words(w["open"])) if w["open"] else "; nothing is open")])
    checks += [[x[0], "failed", f"not as its file says, which is to {x[1]} it: {x[2]}" if x[1] != "run" else x[2]] for x in rows]
    checks += [[f"public-address {i}", "failed", f"it is to have a dynamic one, and none is free at {r['site']}"] for i in s.without]
    return {"checks": checks}


def rules(text):
    """--rule's rules, a line each, as the file has them: those that differ in the network alone are one."""
    out = []
    for r in (read(t) for t in dict.fromkeys(text.split("\n")) if t):
        like = next((o for o in out if (o["protocol"], o.get("port")) == (r["protocol"], r.get("port"))), None)
        if like is None:
            out.append(r)
        else:
            like["from"] += [n for n in r["from"] if n not in like["from"]]
    return out


def main(what, r):
    r = {"new": [], "start": [], "gone": [], "tofu": "", "at": {}, "file": {}, "names": None, **r}
    r["file"] = r["file"] or {}
    for line in r["tofu"].splitlines():
        thing, change, _ = line.split("\t")
        if thing.startswith("instance ") and change in ("create", "remove"):
            r["new" if change == "create" else "gone"].append(thing.split(" ")[1])
    does = {"pools": pools, "room": room, "take": take, "give": give, "undo": lambda r: undo(r, r["names"]),
            "plan": plan, "begin": begin, "end": end, "test": test}[what]
    try:
        return does(r)
    except (ValueError, KeyError, TypeError, AttributeError) as e:
        raise No("refused", f"{r['site']}.yml's public addresses and security groups do not read: {e}") from None


if __name__ == "__main__":
    try:
        if sys.argv[1] == "rules":
            try:
                print(json.dumps(rules(sys.stdin.read()), separators=(",", ":")))
            except ValueError as e:
                raise No("invalid", str(e)) from None
            sys.exit()
        print(json.dumps(main(sys.argv[1], json.load(sys.stdin))))
    except No as e:
        print(json.dumps({"error": {"code": e.code, "why": str(e), "exit": e.status, "done": e.done}}))
        sys.exit(1)
