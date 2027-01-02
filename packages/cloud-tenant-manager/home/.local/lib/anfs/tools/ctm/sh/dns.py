"""A tenant's DNS: the domains it was given, its zones in them and their records, at the DNS server the site
offers (PowerDNS's HTTP API, by the proxy in front of it). The standard library only.

Nothing is kept here: the server has the zones, their records and whose each is (a zone's account, <site>/<env>/<tenant>,
whole). So ctms of several sites use one server, and a name is one tenant's among all of them: lab/acme at one site and
lab/acme at another are two. The site is first as the server knows each site's token by its name, and lets it change
the accounts that begin with it alone. Which domains
a tenant may have is the operator's, in tenant.yml (domains:), and what may be given at all the site's offer.

  dns.py <what> < request.json     {site, owner: <env>/<tenant>, domains: [<those it was given>], lock: <path>,
                                    offer: {api, token_file, certificate, server, port, nameservers, catalog,
                                            parents, reserved}, ..}

  given             domain, others: [{ref, domains}], resolvers: whether it may be given, and is free
  zones             {rows}: its zones; domain: those that are in it
  zone              zone: one
  zone-create       zone
  zone-remove       zone, force: with its records; dry
  records           {rows} of zone; name and type: that one
  record-create     zone, name, type, ttl, values
  record-update     zone, name, type, and what of ttl and values is to change
  record-remove     zone, name, type, dry
  test              {checks: [[thing, ok|failed, detail]..]}

A refusal is {"error": {field, code, why, exit}} and 1. What a tenant may not have is refused in the same words
whether it is reserved, another's, or not given: which of them is not said. Values are written again here
from what was read of them, never passed on, so nothing in one is the server's to understand.
"""
import contextlib
import fcntl
import ipaddress
import json
import os
import re
import sys
import time
import urllib.parse

if __name__ == "__main__":
    # the server's: model.py takes the rules of names from here at each run of ctm, and waits for none of these
    import http.client
    import secrets
    import socket
    import ssl
    import struct

LABEL = re.compile(r"[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?")
# a record's own labels: _acme-challenge, _sip._tcp; * alone, and first
OWN = re.compile(r"[a-z0-9_]([a-z0-9_-]{0,61}[a-z0-9_])?")
TYPES = ("A", "AAAA", "CNAME", "TXT", "MX", "SRV")
ZONES, RECORDS, VALUES, TEXT = 20, 500, 20, 2048   # a tenant's, a zone's, a record's, a text's characters
KINDS = (1, 2, 5, 15, 16, 28, 33, 65)   # A, NS, CNAME, MX, TXT, AAAA, SRV, HTTPS: what a public name is known by
TTL, TTL_LEAST, TTL_MOST = 300, 30, 86400


class No(Exception):
    def __init__(self, field, code, why, exit=1):
        super().__init__(why)
        self.said = {"field": field, "code": code, "why": why, "exit": exit}


class Refused(Exception):
    """The server's answer, not 2xx."""

    def __init__(self, status, why):
        super().__init__(f"{status} {why}".rstrip())
        self.status = status


# --- Names ------------------------------------------------------------------------------------------

def domain(text):
    """A domain as it is kept, lower case and no dot at its end; None when it is not one of two labels or more."""
    text = text.strip().lower().removesuffix(".") if isinstance(text, str) else ""
    labels = text.split(".")
    return text if len(labels) > 1 and len(text) <= 200 and all(map(LABEL.fullmatch, labels)) else None


def within(name, over):
    """name is over, or a name in it."""
    return name == over or name.endswith("." + over)


def meet(a, b):
    return within(a, b) or within(b, a)


def may_be_given(name, offer):
    """Why the site gives this domain to nobody; "" when it may be given."""
    parents, reserved = offer.get("parents") or [], offer.get("reserved") or []
    if not any(within(name, p) and name != p for p in parents):
        return f"it is not in {' or '.join(parents) or 'a domain this site gives names of'}"
    for r in reserved:
        if meet(name, r):
            return f"{r} is reserved" + ("" if within(name, r) else f", and {name} would hide it")
    return ""


def owner_name(text, zone):
    """A record's name in full, from @, a name in the zone, or the full name; "" what is wrong with it."""
    text = text.strip().lower().removesuffix(".")
    full = zone if text == "@" else text if within(text, zone) else f"{text}.{zone}"
    labels = full.removesuffix(zone).removesuffix(".").split(".") if full != zone else []
    if labels[:1] == ["*"]:
        labels = labels[1:]
    if not text or len(full) > 253 or not all(map(OWN.fullmatch, labels)):
        raise No("name", "invalid", "a record's name is @ (the zone itself) or labels of letters, digits, - and _, with dots between; "
                 "the first may be *, for every name there")
    return full


def short(full, zone):
    return "@" if full == zone else full.removesuffix("." + zone)


def target(text):
    """A host that a value names, in full, with its dot."""
    text = text.strip().lower().removesuffix(".")
    labels = text.split(".")
    if len(labels) < 2 or len(text) > 253 or not all(map(OWN.fullmatch, labels)):
        raise ValueError("a host's full name is meant, e.g. web.example.com")
    return text + "."


def number(text, most=65535):
    if not re.fullmatch(r"[0-9]{1,5}", text) or int(text) > most:
        raise ValueError(f"{text!r} is not a number of 0 to {most}")
    return str(int(text))


# --- Values -----------------------------------------------------------------------------------------

def written(kind, value):
    """A value as the server keeps it."""
    if kind == "A":
        return str(ipaddress.IPv4Address(value.strip()))
    if kind == "AAAA":
        a = ipaddress.IPv6Address(value.strip())
        if a.scope_id:
            raise ValueError("an address with no %")
        return str(a)
    if kind == "CNAME":
        return target(value)
    if kind in ("MX", "SRV"):
        parts, form = value.split(), {"MX": "10 mail.example.com", "SRV": "10 5 443 web.example.com"}[kind]
        if len(parts) != len(form.split()):
            raise ValueError(f"write it as {form}")
        return " ".join([*map(number, parts[:-1]), target(parts[-1])])
    if not value or len(value) > TEXT or not re.fullmatch(r"[ -~]*", value):
        raise ValueError(f"a text is 1 to {TEXT} printable ASCII characters")
    return " ".join('"' + re.sub(r'(["\\])', r"\\\1", value[i:i + 255]) + '"' for i in range(0, len(value), 255))


def read(kind, content):
    """A value as it was given."""
    if kind == "TXT":
        parts = re.findall(r'"((?:[^"\\]|\\.)*)"', content)
        return "".join(re.sub(r"\\([0-9]{3}|.)", lambda m: chr(int(m[1])) if len(m[1]) == 3 else m[1], p) for p in parts)
    return content.removesuffix(".") if kind in ("CNAME", "MX", "SRV") else content


def values(kind, given):
    out = []
    for v in given:
        try:
            out.append(written(kind, v))
        except ValueError as e:
            raise No("value", "invalid", f"that is not a value of {kind}: {e}") from None
    out = list(dict.fromkeys(out))
    if not out:
        raise No("value", "required", "say at least one value")
    if len(out) > (1 if kind == "CNAME" else VALUES):
        raise No("value", "invalid", "a CNAME has one value" if kind == "CNAME" else f"{VALUES} values at most")
    return out


def not_itself(kind, full, contents):
    if kind == "CNAME" and contents == [full + "."]:
        raise No("value", "invalid", "a CNAME does not name itself")


def ttl_of(r):
    t = r.get("ttl")
    if t is None:
        return None
    if not re.fullmatch(r"[0-9]{1,6}", str(t)) or not TTL_LEAST <= int(t) <= TTL_MOST:
        raise No("ttl", "invalid", f"{t} is not a number of seconds from {TTL_LEAST} to {TTL_MOST}")
    return int(t)


def kind_of(r):
    kind = str(r.get("type") or "").upper()
    if kind not in TYPES:
        raise No("type", "invalid", f"a record's type is one of {', '.join(TYPES)}")
    return kind


# --- The server ---------------------------------------------------------------------------------------

class Server:
    def __init__(self, offer):
        at = urllib.parse.urlsplit(offer["api"])
        self.host, self.port, self.changing = at.hostname, at.port or 443, False
        try:
            with open(offer["token_file"]) as f:
                self.token = f.readline().strip()
            self.trust = ssl.create_default_context(cafile=offer["certificate"])
        except OSError as e:
            raise No("site", "unavailable", f"the DNS server's token or certificate does not read: {e.strerror or e}") from None

    def call(self, method, zone="", body=None):
        c = http.client.HTTPSConnection(self.host, self.port, timeout=15, context=self.trust)
        self.changing = self.changing or method != "GET"
        try:
            c.request(method, "/api/v1/servers/localhost/zones" + (f"/{zone}." if zone else ""),
                      json.dumps(body) if body is not None else None, {"X-API-Key": self.token, "Content-Type": "application/json"})
            r = c.getresponse()
            out = r.read()
        finally:
            c.close()
        if r.status == 503:   # the proxy's: it has no server to hand it to, and has not
            raise No("site", "unavailable", "the DNS server is down; nothing is changed")
        if r.status in (502, 504):   # the proxy's: handed on, and no answer
            raise OSError(f"the proxy says {r.status}")
        if r.status // 100 != 2:
            try:
                why = json.loads(out)["error"]
            except (ValueError, KeyError, TypeError):
                why = ""
            raise Refused(r.status, why)
        return json.loads(out) if out.strip() else None

    def zones(self):
        """Every zone there, {name: whose}."""
        return {z["name"].removesuffix("."): z.get("account") or "" for z in self.call("GET")}


def ask(server, port, name, kind, want_recursion=False):
    """One question by UDP: (the code of the answer, whether it is the server's own, its first record's data)."""
    at = secrets.randbelow(65536)
    q = struct.pack(">6H", at, 0x100 if want_recursion else 0, 1, 0, 0, 0)
    q += b"".join(bytes([len(x)]) + x.encode() for x in name.split(".")) + b"\0" + struct.pack(">2H", kind, 1)
    with socket.socket(socket.AF_INET6 if ":" in server else socket.AF_INET, socket.SOCK_DGRAM) as s:
        s.settimeout(3)
        s.connect((server, int(port)))
        for _ in range(2):
            s.send(q)
            with contextlib.suppress(socket.timeout):
                while True:
                    a = s.recv(4096)
                    if len(a) >= len(q) and a[:2] == q[:2] and a[12:len(q)].lower() == q[12:].lower():
                        break
                flags, count = struct.unpack(">H", a[2:4])[0], struct.unpack(">H", a[6:8])[0]
                data = b""
                if count:
                    i = len(q)
                    while a[i] and a[i] < 0xC0:
                        i += a[i] + 1
                    i += 2 if a[i] else 1
                    data = a[i + 10:i + 10 + struct.unpack(">H", a[i + 8:i + 10])[0]]
                return flags & 15, bool(flags & 0x400), data
    raise OSError(f"no answer from {server} port {port}")


# --- What is asked ------------------------------------------------------------------------------------

def given(r, s):
    """Whether the operator may give a tenant this domain; whose it is instead is told, as the operator asks."""
    name = domain(r["domain"])
    if not name:
        raise No("domain", "invalid", "that is not a domain: lower-case letters, digits and dashes, two labels or more, e.g. acme.example.com")
    if why := may_be_given(name, r["offer"]):
        raise No("domain", "refused", f"{name} is not given to a tenant: {why}")
    for o in r["others"]:
        if other := next((d for d in o["domains"] if meet(name, d)), None):
            raise No("domain", "taken", f"{name} meets {other}, which {o['ref']} was given", 73)
    for zone, whose in s.zones().items():
        if meet(name, zone) and whose != r["account"]:
            raise No("domain", "taken", f"{name} meets the zone {zone}, which is {whose or 'nobody of ctm'}'s at the DNS server", 73)
    # with our answer in front of it, what the public DNS has there would be hidden on our own network
    if public(name, r["resolvers"]):
        raise No("domain", "public", f"{name}, or a name in it, is in the public DNS: on our network ours would hide it")
    return {"domain": name}


def public(name, resolvers):
    """Whether the public DNS has the name, or one in it. A name that is only on the way to another has no data and is there
    (code 0). Some signed zones say that of every name, so one made up beside it is asked too: when it is
    no different, the name has to have data itself."""
    why = "no resolver is set"
    for at in resolvers:
        host, _, port = at.partition("#")

        def look(n, kind):
            code, _, data = ask(host, port or 53, n, kind, True)
            if code not in (0, 3):
                raise OSError(f"{host} answered with code {code}")
            return code == 0, bool(data)

        try:
            if not look(name, 1)[0]:
                return False
            if any(look(name, kind)[1] for kind in KINDS):
                return True
            return not look(f"ctm-{secrets.token_hex(8)}.{name.partition('.')[2]}", 1)[0]
        except (OSError, IndexError, struct.error) as e:
            why = str(e)
    raise No("domain", "unconfirmed", f"whether {name} is in the public DNS is not known: {why}; nothing is changed")


def may_not(r, name):
    return No("zone", "refused", f"{r['owner'].rpartition('/')[2]} may not have a zone {name}: its zones are in the domains that the "
              f"operator gave it ({', '.join(r['domains']) or 'none yet'}), and a name there may still be kept from it")


def mine(r, s):
    """A zone of this tenant's as the server has it; another's is as one that is not there."""
    name = domain(r["zone"])
    none = No("zone", "unknown", f"{r['owner'].rpartition('/')[2]} has no zone {name or 'of that name'}")
    if not name:
        raise none
    try:
        z = s.call("GET", name)
    except Refused as e:
        if e.status == 404:
            raise none from None
        raise
    if z.get("account") != r["account"]:
        raise none
    return name, z


def rows(zone, z, site):
    """A zone's records, but for those that are the server's (its SOA, its NS)."""
    out = []
    for x in z["rrsets"]:
        name = x["name"].removesuffix(".")
        if x["type"] == "SOA" or x["type"] == "NS" and name == zone:
            continue
        out.append({"name": short(name, zone), "zone": zone, "type": x["type"], "ttl": x["ttl"], "site": site, "fqdn": name,
                    "values": sorted(read(x["type"], v["content"]) for v in x["records"])})
    return sorted(out, key=lambda x: (x["name"] != "@", x["name"], x["type"]))


def shown(r, name, z):
    o = r["offer"]
    return {"name": name, "site": r["site"], "records": len(rows(name, z, r["site"])), "serial": z.get("serial"),
            "nameservers": [v["content"].removesuffix(".") for x in z["rrsets"] if x["type"] == "NS" and x["name"] == name + "."
                            for v in x["records"]], "server": o["server"]}


def zones(r, s):
    over = r.get("domain")
    return {"rows": [shown(r, n, s.call("GET", n)) for n, whose in sorted(s.zones().items())
                     if whose == r["account"] and (not over or within(n, over))]}


def zone(r, s):
    return shown(r, *mine(r, s))


def zone_create(r, s):
    name = domain(r["zone"])
    if not name:
        raise No("zone", "invalid", "that is not a domain: lower-case letters, digits and dashes, two labels or more, e.g. acme.example.com")
    if not any(within(name, d) for d in r["domains"]) or may_be_given(name, r["offer"]):
        raise may_not(r, name)
    there = s.zones()
    own = [n for n, whose in there.items() if whose == r["account"]]
    for n, whose in there.items():
        if meet(name, n):
            if whose != r["account"]:
                raise may_not(r, name)
            raise No("zone", "taken", f"it has a zone {n} already" + ("" if n == name else ": one zone is not inside another. A record's name "
                     "may have dots in it instead"), 73)
    if len(own) >= ZONES:
        raise No("zone", "quota", f"a tenant has {ZONES} zones at most")
    catalog = r["offer"].get("catalog")
    body = {"name": name + ".", "kind": "Master" if catalog else "Native", "account": r["account"], "soa_edit_api": "INCREASE",
            "nameservers": [n.rstrip(".") + "." for n in r["offer"].get("nameservers") or []]}
    try:
        s.call("POST", body={**body, "catalog": catalog.rstrip(".") + "."} if catalog else body)
    except Refused as e:
        if e.status == 409:   # another ctm was first
            raise may_not(r, name) from None
        raise
    except (OSError, http.client.HTTPException) as e:
        try:
            mine({**r, "zone": name}, s)   # made, and only the answer lost
        except No:
            raise e from None
    return zone({**r, "zone": name}, s)


def zone_remove(r, s):
    name, z = mine(r, s)
    n = len(rows(name, z, r["site"]))
    if n and not r.get("force"):
        raise No("zone", "not_empty", f"{name} has {n} record{'s' * (n != 1)}: force removes them too")
    if not r.get("dry"):
        s.call("DELETE", name)
    return {"name": name, "records": n}


def records(r, s):
    name, z = mine(r, s)
    out = rows(name, z, r["site"])
    if r.get("name"):
        full, kind = owner_name(r["name"], name), kind_of(r)
        out = [x for x in out if x["fqdn"] == full and x["type"] == kind]
        if not out:
            raise No("name", "unknown", f"{name} has no {kind} record {short(full, name)}")
    return {"rows": out}


def put(r, s, zone, x, how):
    """A record made so, or away; what the server has of it is read again when its answer is lost."""
    rr = {"name": x["fqdn"] + ".", "type": x["type"], "changetype": how}
    if how == "REPLACE":
        rr |= {"ttl": x["ttl"], "records": [{"content": v, "disabled": False} for v in x["contents"]]}
    try:
        s.call("PATCH", zone, {"rrsets": [rr]})
    except (OSError, http.client.HTTPException):
        now = next((y for y in rows(*mine(r, s), r["site"]) if y["fqdn"] == x["fqdn"] and y["type"] == x["type"]), None)
        if now is not None if how == "DELETE" else not now or now["ttl"] != x["ttl"] or now["values"] != x["values"]:
            raise


def record(zone, full, kind, ttl, contents, site):
    return {"name": short(full, zone), "zone": zone, "type": kind, "ttl": ttl, "site": site, "fqdn": full,
            "values": sorted(read(kind, v) for v in contents), "contents": contents}


def record_create(r, s):
    kind, ttl = kind_of(r), ttl_of(r) or TTL
    contents = values(kind, r.get("values") or [])
    name, z = mine(r, s)
    full, there = owner_name(r["name"], name), rows(name, z, r["site"])
    here = {x["type"] for x in there if x["fqdn"] == full}
    at = short(full, name)
    if kind in here:
        raise No("name", "taken", f"{name} has the {kind} record {at} already: update it, with all its values", 73)
    not_itself(kind, full, contents)
    if kind == "CNAME" and full == name:
        raise No("type", "invalid", "the zone itself (@) is no CNAME: DNS allows none there. Give it an A record")
    if kind == "CNAME" and here or "CNAME" in here:
        raise No("type", "taken", f"{at} has {', '.join(sorted(here))} already: a CNAME is the only record of its name", 73)
    if len(there) >= RECORDS:
        raise No("name", "quota", f"a zone has {RECORDS} records at most")
    x = record(name, full, kind, ttl, contents, r["site"])
    put(r, s, name, x, "REPLACE")
    return x


def record_update(r, s):
    had, kind, ttl = records(r, s)["rows"][0], kind_of(r), ttl_of(r)
    contents = values(kind, had["values"] if r.get("values") is None else r["values"])
    not_itself(kind, had["fqdn"], contents)
    x = record(had["zone"], had["fqdn"], kind, had["ttl"] if ttl is None else ttl, contents, r["site"])
    changed = [k for k in ("ttl", "values") if x[k] != had[k]]
    if changed:
        put(r, s, had["zone"], x, "REPLACE")
    return {**x, "changed": changed}


def record_remove(r, s):
    had = records(r, s)["rows"][0]
    if not r.get("dry"):
        put(r, s, had["zone"], had, "DELETE")
    return had


def test(r, s):
    """Each of its zones: still in a domain it was given, and answered as the server's API has it."""
    checks = []
    for name, whose in sorted(s.zones().items()):
        if whose != r["account"]:
            continue
        odd, z = [], s.call("GET", name)
        if not any(within(name, d) for d in r["domains"]) or may_be_given(name, r["offer"]):
            odd.append("it is in no domain the tenant may have now")
        try:
            code, own, data = ask(r["offer"]["server"], r["offer"].get("port") or 53, name, 6)
            if code or not own or len(data) < 20:
                odd.append(f"{r['offer']['server']} does not answer for it (code {code})")
            elif struct.unpack(">I", data[-20:-16])[0] != z["serial"]:
                odd.append(f"{r['offer']['server']} answers with an older copy of it")
        except (OSError, IndexError, struct.error) as e:
            odd.append(str(e))
        n = len(rows(name, z, r["site"]))
        checks.append([f"dns-zone {name}", "failed" if odd else "ok", "; ".join(odd) or f"{n} record{'s' * (n != 1)}, answered at {r['offer']['server']}"])
    return {"checks": checks}


ASKED = {"given": given, "zones": zones, "zone": zone, "zone-create": zone_create, "zone-remove": zone_remove, "records": records,
         "record-create": record_create, "record-update": record_update, "record-remove": record_remove, "test": test}


@contextlib.contextmanager
def alone(path, change):
    """One change at a time of this ctm's: what is looked at first is then still so."""
    if not change:
        yield
        return
    os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
    with open(path, "a") as lock:
        for left in range(300, -1, -1):
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                if not left:
                    raise No("site", "locked", "another ctm changes this site's DNS", 75) from None
                time.sleep(0.1)
        yield


def main(what, r):
    r["account"] = f"{r['site']}/{r['owner']}"
    with alone(r["lock"], what.endswith(("create", "update", "remove"))):
        s = Server(r["offer"])
        try:
            return ASKED[what](r, s)
        except Refused as e:
            known = f" (the server has to know this site's token as {r['site']})" if e.status in (401, 403) else ""
            raise No("site", "refused", f"the DNS server refused it: {e}{known}") from None
        except (OSError, http.client.HTTPException) as e:
            why = f"the DNS server did not answer: {e or type(e).__name__}"
            raise No("site", *(("unconfirmed", f"{why}; look whether it is changed before trying again") if s.changing
                               else ("unavailable", f"{why}; nothing is changed"))) from None


if __name__ == "__main__":
    try:
        answer, rc = main(sys.argv[1], json.load(sys.stdin)), 0
    except No as e:
        answer, rc = {"error": e.said}, 1
    print(json.dumps(answer))
    sys.exit(rc)
