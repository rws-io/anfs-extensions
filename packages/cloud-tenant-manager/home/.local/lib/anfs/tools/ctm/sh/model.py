"""What a tenant's files ask of a site: checked, summed against each site's quota, numbered. Pure: JSON in,
JSON out; it reads no file, no network and no secret. The standard library only.

  model.py check < request.json    the files and the quota alone: no site asked
  model.py update < request.json   check them as they would be with a quota or keys changed
  model.py key < text              whether a public key that is given is whole: what is wrong, or nothing
  model.py build < request.json    check, then the site's offer, then the model the plan is made from

The request (sh/tenant.sh): {ref, site, tenant: <tenant.yml>, sites: {<site>: <site>.yml},
stored: {<site>: <GiB of its buckets>}, others: [{ref, name, number, domains}], ledger: {<number>: <ref>}, and for build: offer: <cim cluster
offer's>, numbers: {<instance>: nn} (as given before), dns: [..],
was: <the last apply's instances, model.json's>}.

The answer: {problems: [[file, rule, what]...], sums: [[what, used, quota]...], model: {..}}: sums at
the site, model from build, both only with no problem. update takes {.., update: {site: <the one
whose own quota it is, or "">, quota: {..}, keys: [..], none: <no keys at all>}} and answers what update() says.

THE NUMBERS, the same scheme at every site, so that nothing of two sites ever collides:
  site      the second octet of the site's range (10.43.0.0/16: 43)
  tenant    tenant.yml's number, 1 to 254: the third octet. The same at every site
  instance  01 to 99, given on its first apply, kept while the instance is declared
  VM ID     <site><tenant, 3 digits><instance, 2 digits>     4300101
  VNI       <site><tenant, 3 digits><network, 1 digit>       430011
  VNet      t<VNI>, at most 8 characters                      t430011
  address   10.<site>.<tenant>.<10 + instance>                10.43.1.11
.1 is the router's shared address, .2 and .3 its members' own; up to .9 is kept for it.
"""
import base64
import hashlib
import ipaddress
import json
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
import dns  # noqa: E402  (beside this file: -I leaves its directory out)
import images  # noqa: E402
import public  # noqa: E402

NAME = re.compile(r"^[a-z]([a-z0-9-]{0,18}[a-z0-9])?$")
QUOTA = ("instances", "cores", "memory", "disk")
# the static public addresses a tenant may hold at a site, and what holds where a quota does not say
STATICS, STATICS_DEFAULT = "public_addresses", 1
# what its buckets may hold together there (sh/buckets.py has them), in GiB, and where a quota does not say
STORAGE, STORAGE_DEFAULT = "storage", 10
# the images of its own it may have there (cim's offer lists them: held to it as one is saved)
IMAGES, IMAGES_DEFAULT = "images", 5
# what a plan needs of the offer; front_door and buckets are not among them
NEEDS = ("api", "account", "zone", "range", "mtu", "cpu", "images", "storage", "vxlan")
# a login at the console: a Linux user's name, and crypt(3)'s sha512, whole. Proxmox passes on what
# begins $6$ as it is, and would hash anything else again
LOGIN = re.compile(r"[a-z_][a-z0-9_-]{0,31}")
SHA512 = re.compile(r"\$6\$(rounds=[1-9][0-9]{3,8}\$)?[./A-Za-z0-9]{1,16}\$[./A-Za-z0-9]{86}")
# a public key on its one line
KEY = re.compile(r"^(ssh-(ed25519|rsa)|ecdsa-sha2-\S+|sk-\S+) [A-Za-z0-9+/=]+( [^\n]*)?$")
MIN_MEMORY, MIN_DISK = 256, 3  # MiB; GiB (Debian 13's cloud image is 3: a disk does not shrink)
FIRST_HOST = 10
UNITS = {"memory": ({"M": 1, "G": 1024}, "512M or 2G"), "disk": ({"G": 1, "T": 1024}, "10G")}


def key_problem(text):
    """What is wrong with a public key on its one line. Its base64 is fields, each its length and then its
    bytes: the type first, and nothing cut off. Proxmox refuses one with a part missing only when the VM
    is half made. For a key being given: one that is in a file already is held to its line alone."""
    if not KEY.fullmatch(text):
        return "is not a public key (the .pub file's one line)"
    kind, body, fields = text.split(" ")[0], text.split(" ")[1], []
    try:
        rest = base64.b64decode(body, validate=True)
    except ValueError:
        rest = b"?"
    while len(rest) >= 4 and int.from_bytes(rest[:4], "big") <= len(rest) - 4:
        n = 4 + int.from_bytes(rest[:4], "big")
        fields.append(rest[4:n])
        rest = rest[n:]
    if rest or len(fields) < 2 or fields[0] != kind.encode() or kind == "ssh-ed25519" and len(fields[1]) != 32:
        return "is not a whole public key: part of it is missing or changed (the .pub file's one line, as it is)"
    return ""


def whole(v):
    return isinstance(v, int) and not isinstance(v, bool)


def size(kind, v):
    """memory in MiB, disk in GiB, from 512M, 2G; None when it is not one. The unit is always said."""
    units, _ = UNITS[kind]
    m = re.match(r"^([1-9][0-9]{0,6})([A-Z])$", v) if isinstance(v, str) else None
    return int(m[1]) * units[m[2]] if m and m[2] in units else None


def said(kind, n):
    if kind == "memory":
        return f"{n // 1024}G" if n and n % 1024 == 0 else f"{n}M"
    return f"{n}G" if kind == "disk" else str(n)


class Files:
    """The tenant's files, read into plain numbers; what is wrong with them, all of it, at once."""

    def __init__(self, r):
        self.r, self.problems = r, []
        # quota: the tenant's, which holds at each site by itself; own: that of a site which has one,
        # in its place there
        self.quota, self.own, self.instances, self.dns, self.used, self.statics = {}, {}, {}, {}, {}, {}
        self.tenant_keys = True
        self.tenant()
        for site, doc in sorted(r["sites"].items()):
            self.site(site, doc)
        self.sums()

    def no(self, file, rule, what):
        self.problems.append([file, rule, what])

    def keys(self, file, where, doc, known):
        for k in doc:
            if k not in known:
                self.no(file, "key", f"{where}{k}: not a key ctm knows ({', '.join(known)})")

    def number(self, file, where, kind, v, least=1):
        if kind in UNITS:
            n = size(kind, v)
            if n is None:
                self.no(file, kind, f"{where}: {json.dumps(v)} is not a size: write {UNITS[kind][1]}")
        else:
            n = v if whole(v) else None
            if n is None:
                self.no(file, kind, f"{where}: {json.dumps(v)} is not a whole number")
        if n is not None and n < least:
            self.no(file, kind, f"{where}: {said(kind, n)} is less than {said(kind, least)}")
        return n

    def tenant(self):
        f, r, t = "tenant.yml", self.r, self.r["tenant"]
        if not isinstance(t, dict):
            return self.no(f, "file", "not a map (name, number, sites, quota, ssh_keys)")
        self.keys(f, "", t, ("name", "number", "sites", "quota", "ssh_keys", "domains"))
        name, number = t.get("name"), t.get("number")
        if not isinstance(name, str) or not NAME.match(name):
            self.no(f, "name", f"name: {json.dumps(name)} is not 1 to 20 lower-case letters, digits and dashes, a letter first")
        elif name != r["ref"].split("/")[-1]:
            self.no(f, "name", f"name: {name} is not its directory's, {r['ref']}")
        if not whole(number) or not 1 <= number <= 254:
            self.no(f, "number", f"number: {json.dumps(number)} is not 1 to 254 (it is the third octet of the tenant's addresses)")
        for o in r["others"]:
            if o["ref"] == r["ref"]:
                continue
            if whole(number) and o.get("number") == number:
                self.no(f, "number", f"number: {number} is {o['ref']}'s already")
            if o.get("name") == name:
                self.no(f, "name", f"name: {name} is {o['ref']}'s already: a tenant's name is its own in every environment")
        had = r["ledger"].get(str(number))
        if had and had != r["ref"]:
            self.no(f, "number", f"number: {number} was {had}'s: a tenant's number is not used again")
        sites = t.get("sites")
        if not isinstance(sites, list) or not sites or not all(isinstance(s, str) and s for s in sites):
            self.no(f, "sites", "sites: a list of the sites it may use, e.g. [lab]")
        else:
            for s in r["sites"]:
                if s not in sites:
                    self.no(f"{s}.yml", "sites", f"{s} is not one of tenant.yml's sites ({', '.join(sites)})")
        self.quota = self.quotas(f, t.get("quota"))
        # none is fine: an instance has a key of its own, or a login at its console (site)
        keys = t.get("ssh_keys") or []
        if not isinstance(keys, list):
            self.no(f, "ssh_keys", "ssh_keys: not a list of public keys")
        else:
            self.tenant_keys = bool(keys)
            for k in keys:
                if not isinstance(k, str) or not KEY.match(k):
                    # never quoted: a private key pasted here must not be printed
                    self.no(f, "ssh_keys", f"ssh_keys: entry {keys.index(k) + 1} is not a public key on one line")

        self.domains(f, t.get("domains") or [])

    def domains(self, f, given):
        """What it may have DNS zones in: what the site gives names of at all is asked when one is used (sh/dns.py)."""
        if not isinstance(given, list):
            return self.no(f, "domains", "domains: not a list, e.g. [acme.example.com]")
        for n, d in enumerate(given):
            if dns.domain(d) != d:
                self.no(f, "domains", f"domains: {json.dumps(d)} is not a domain: two labels or more, lower case, e.g. acme.example.com")
                continue
            for other in given[:n]:
                if isinstance(other, str) and dns.meet(d, other):
                    self.no(f, "domains", f"domains: {d} and {other}: one is enough, the names in it are given with it")
            for o in self.r["others"]:
                for other in o.get("domains") or [] if isinstance(o.get("domains") or [], list) else []:
                    if o["ref"] != self.r["ref"] and isinstance(other, str) and dns.meet(d, other):
                        self.no(f, "domains", f"domains: {d} meets {other}, which {o['ref']} was given")

    def quotas(self, f, q):
        """A quota in plain numbers; None for what is not one."""
        out = {}
        if not isinstance(q, dict):
            self.no(f, "quota", "quota: a map: {instances: 2, cores: 2, memory: 1G, disk: 20G}")
            return out
        self.keys(f, "quota.", q, (*QUOTA, STATICS, STORAGE, IMAGES))
        for k in QUOTA:
            if k not in q:
                self.no(f, "quota", f"quota.{k}: not said")
            else:
                out[k] = self.number(f, f"quota.{k}", k, q[k])
        # not said: a site's own quota leaves it to tenant.yml's, and that to the default
        out[STATICS] = self.number(f, f"quota.{STATICS}", STATICS, q[STATICS], 0) if STATICS in q else self.quota.get(STATICS, STATICS_DEFAULT)
        out[IMAGES] = self.number(f, f"quota.{IMAGES}", IMAGES, q[IMAGES], 0) if IMAGES in q else self.quota.get(IMAGES, IMAGES_DEFAULT)
        if STORAGE not in q:
            out[STORAGE] = self.quota.get(STORAGE, STORAGE_DEFAULT)
        else:
            out[STORAGE] = 0 if q[STORAGE] == "0G" else self.number(f, f"quota.{STORAGE}", "disk", q[STORAGE])
        return out

    def at(self, site):
        """The quota that holds at a site."""
        return self.own.get(site, self.quota)

    def site(self, site, doc):
        f = f"{site}.yml"
        doc = {} if doc is None else doc
        if not isinstance(doc, dict):
            return self.no(f, "file", "not a map (quota, networks, instances, public_addresses, security_groups)")
        self.keys(f, "", doc, ("quota", "networks", "instances", "public_addresses", "security_groups"))
        if "quota" in doc:
            self.own[site] = self.quotas(f, doc["quota"])
        nets = doc.get("networks") or {"default": {}}
        if not isinstance(nets, dict) or list(nets) != ["default"]:
            self.no(f, "networks", "networks: one, named default, is what ctm makes today")
        else:
            net = nets["default"] or {}
            self.keys(f, "networks.default.", net, ("dns",))
            dns = net.get("dns")
            try:
                self.dns[site] = [str(ipaddress.ip_address(a)) for a in dns] if dns else None
            except (ValueError, TypeError):
                self.no(f, "networks", f"networks.default.dns: {json.dumps(dns)} is not a list of addresses")
        want = doc.get("instances") or {}
        if not isinstance(want, dict):
            return self.no(f, "instances", "instances: a map, a name each")
        self.instances[site] = {}
        groups = self.groups(f, doc)
        self.statics[site] = self.addresses(f, doc, want)
        for name, i in want.items():
            where = f"instances.{name}"
            if not NAME.match(str(name)):
                self.no(f, "instances", f"{where}: a name is 1 to 20 lower-case letters, digits and dashes, a letter first")
                continue
            if not isinstance(i, dict):
                self.no(f, "instances", f"{where}: a map: {{image: debian-13, cores: 1, memory: 512M, disk: 10G}}")
                continue
            self.keys(f, where + ".", i, ("image", "cores", "memory", "disk", "state", "tenant_keys", "ssh_public_key", "console", "public_address", "security_groups"))
            if i.get("state", "running") not in ("running", "stopped"):
                self.no(f, "instances", f"{where}.state: {json.dumps(i['state'])} is not running or stopped (not said: running)")
            if not isinstance(i.get("public_address", False), bool):
                self.no(f, "instances", f"{where}.public_address: {json.dumps(i['public_address'])} is not true or false (true: a dynamic one; not said: false)")
            has = i.get("security_groups", [])
            if not isinstance(has, list) or not all(isinstance(g, str) for g in has):
                self.no(f, "instances", f"{where}.security_groups: a list of their names, e.g. [web]")
            else:
                for g in has:
                    if g not in groups:
                        self.no(f, "instances", f"{where}.security_groups: there is no group {json.dumps(g)} (security_groups: {', '.join(groups) or 'none'})")
            if not isinstance(i.get("image"), str) or not i["image"]:
                self.no(f, "instances", f"{where}.image: not said")
            key = i.get("ssh_public_key")
            if key is not None and not (isinstance(key, str) and KEY.fullmatch(key)):
                # never quoted, as the tenant's
                self.no(f, "instances", f"{where}.ssh_public_key: that is not a public key on one line")
            # not said: they are used, as in the files of before 0.6.0
            shared = i.get("tenant_keys", True)
            if not isinstance(shared, bool):
                self.no(f, "instances", f"{where}.tenant_keys: {json.dumps(shared)} is not true or false (not said: true)")
            elif not key and not i.get("console") and not (shared and self.tenant_keys):
                self.no(f, "instances", f"{where}.ssh_public_key: nobody could log in: a key of its own, tenant_keys: true "
                        "with ssh_keys in tenant.yml, or a console login")
            self.instances[site][name] = {
                "image": i.get("image"),
                "cores": self.number(f, f"{where}.cores", "cores", i.get("cores")),
                "memory": self.number(f, f"{where}.memory", "memory", i.get("memory"), MIN_MEMORY),
                "disk": self.number(f, f"{where}.disk", "disk", i.get("disk"), MIN_DISK),
                "running": i.get("state", "running") == "running",
                "key": key, "tenant_keys": shared,
                "console": self.console(f, f"{where}.console", i.get("console")),
            }

    def groups(self, f, doc):
        """The names of the site's security groups, each a list of rules; what is wrong with them, said."""
        all_, known = doc.get("security_groups") or {}, []
        if not isinstance(all_, dict):
            self.no(f, "security_groups", "security_groups: a map, a name each: {web: [{protocol: tcp, port: 443, from: [0.0.0.0/0]}]}")
            return known
        for name, rules in all_.items():
            where = f"security_groups.{name}"
            known.append(name)
            if not NAME.match(str(name)):
                self.no(f, "security_groups", f"{where}: a name is 1 to 20 lower-case letters, digits and dashes, a letter first")
            if rules is not None and not isinstance(rules, list):
                self.no(f, "security_groups", f"{where}: a list of rules")
                continue
            if len(rules or []) > public.RULES:
                self.no(f, "security_groups", f"{where}: {len(rules)} rules, and a group has {public.RULES} at most")
            for n, r in enumerate(rules or [], 1):
                try:
                    public.rule(r)
                except ValueError as e:
                    self.no(f, "security_groups", f"{where}: rule {n}: {e}")
        return known

    def addresses(self, f, doc, instances):
        """How many static addresses the tenant holds at the site; what is wrong with them, said."""
        all_, of, at = doc.get("public_addresses") or {}, {}, {}
        if not isinstance(all_, dict):
            self.no(f, "public_addresses", "public_addresses: a map, a name each: {web: {address: 172.31.1.164, instance: web1}}")
            return 0
        for name, a in all_.items():
            where = f"public_addresses.{name}"
            if not NAME.match(str(name)) or str(name).startswith(public.DYNAMIC):
                self.no(f, "public_addresses", f"{where}: a name is 1 to 20 lower-case letters, digits and dashes, a letter first, and does not begin {public.DYNAMIC}")
            if not isinstance(a, dict):
                self.no(f, "public_addresses", f"{where}: a map: {{address: 172.31.1.164, instance: web1}}")
                continue
            self.keys(f, where + ".", a, ("address", "instance"))
            try:
                has = str(ipaddress.IPv4Address(a.get("address") if isinstance(a.get("address"), str) else ""))
            except ValueError:
                self.no(f, "public_addresses", f"{where}.address: {json.dumps(a.get('address'))} is not an address: ctm public-address create writes it")
            else:
                if at.setdefault(has, name) != name:
                    self.no(f, "public_addresses", f"{where}.address: {has} is {at[has]}'s already")
            inst = a.get("instance")
            if inst is None:
                continue
            if not isinstance(inst, str) or inst not in instances:
                self.no(f, "public_addresses", f"{where}.instance: there is no instance {json.dumps(inst)}")
            elif of.setdefault(inst, name) != name:
                self.no(f, "public_addresses", f"{where}.instance: {inst} has {of[inst]} already: an instance has one public address")
        return len(all_)

    def console(self, f, where, c):
        """A login at the instance's console, {user, hash}, or None. What is wrong with it is said
        without what was written there: it may be the password itself."""
        if c is None:
            return None
        if not isinstance(c, dict):
            return self.no(f, "instances", f"{where}: a map: {{user: rob, password_hash: $6$...}}")
        self.keys(f, where + ".", c, ("user", "password_hash"))
        user, hashed = c.get("user"), c.get("password_hash")
        for k, v in (("user", user), ("password_hash", hashed)):
            if v in (None, ""):
                self.no(f, "instances", f"{where}.{k}: not said")
        if user not in (None, "") and not (isinstance(user, str) and LOGIN.fullmatch(user)):
            self.no(f, "instances", f"{where}.user: that is not a user's name: 1 to 32 lower-case letters, digits, - and _, a letter first")
        elif user == "root":
            self.no(f, "instances", f"{where}.user: root does not log in: another name, which may become root (sudo)")
        if hashed not in (None, "") and not (isinstance(hashed, str) and SHA512.fullmatch(hashed)):
            self.no(f, "instances", f"{where}.password_hash: that is not a sha512-crypt hash ($6$<salt>$<86 characters>, as openssl passwd -6 makes)")
        return {"user": user, "hash": hashed}

    def sums(self):
        """What the tenant asks for at each site, against its quota there. What was no number is a
        problem already, and is not summed. For a command at one site, that site alone is held to it."""
        for site, here in self.instances.items():
            quota, n = self.at(site), len(here)
            self.used[site] = {"instances": n, **{k: sum(i[k] or 0 for i in here.values()) for k in QUOTA[1:]}}
            for k, used in self.used[site].items():
                if self.r["site"] in ("", site) and quota.get(k) is not None and used > quota[k]:
                    self.no(f"{site}.yml" if site in self.own else "tenant.yml", "quota",
                            f"over the quota at {site}: {k}: {said(k, used)} asked for by "
                            f"{n} instance{'s' * (n != 1)}, the quota is {said(k, quota[k])}")
            held = self.used[site][STATICS] = self.statics.get(site, 0)
            if self.r["site"] in ("", site) and quota.get(STATICS) is not None and held > quota[STATICS]:
                self.no(f"{site}.yml" if site in self.own else "tenant.yml", "quota",
                        f"over the quota at {site}: {STATICS}: {held} asked for, the quota is {quota[STATICS]}")
            held = self.used[site][STORAGE] = (self.r.get("stored") or {}).get(site, 0)
            if self.r["site"] in ("", site) and quota.get(STORAGE) is not None and held > quota[STORAGE]:
                self.no(f"{site}.yml" if site in self.own else "tenant.yml", "quota",
                        f"over the quota at {site}: {STORAGE}: its buckets are {held}G together, the quota is {quota[STORAGE]}G")


def assign(names, had):
    """A number for each instance: the one it had; a new one gets the lowest that none has, one
    being removed by the same apply included (its VM may still be there)."""
    out = {n: had[n] for n in names if n in had}
    taken = set(had.values())
    for n in names:
        if n not in out:
            free = next((k for k in range(1, 100) if k not in taken), None)
            if free is None:
                return None
            out[n] = free
            taken.add(free)
    return out


def build(r, files):
    o, site, no = r["offer"], r["site"], files.no
    if not isinstance(o, dict):
        return no("offer", "offer", f"cim's offer for {site} is not a JSON object")
    if o.get("site") != site:
        return no("offer", "offer", f"cim's offer is {o.get('site')}'s, not {site}'s")
    for k in NEEDS:
        v = o.get(k)
        if not isinstance(v, dict) or not v.get("ok"):
            no("offer", k, f"{site} does not offer {k}: {(v or {}).get('why') or 'not in the offer'}")
    if files.problems:
        return None
    try:
        net = ipaddress.ip_network(o["range"]["cidr"])
    except ValueError:
        return no("offer", "range", f"{o['range']['cidr']} is not a network")
    octet = net.network_address.packed[1] if net.version == 4 else 0
    if net.version != 4 or net.prefixlen != 16 or net.network_address.packed[0] != 10 or not octet:
        return no("offer", "range", f"{net}: ctm numbers a site by its range's second octet, 10.<1 to 255>.0.0/16")
    number, instances = r["tenant"]["number"], files.instances[site]
    subnet = list(net.subnets(new_prefix=24))[number]
    vni = int(f"{octet}{number:03d}1")
    had = {k: v for k, v in r["numbers"].items() if whole(v)}
    given = assign(instances, had)
    if given is None:
        return no(f"{site}.yml", "instances", "a tenant has 99 instances at a site at most")
    nodes, made, hashes = o["zone"]["nodes"], {}, {}
    for name, i in instances.items():
        image, nn, was = images.resolve(i["image"], o, r["tenant"]["name"]), given[name], (r.get("was") or {}).get(name) or {}
        # one that was made keeps what it was made from, which may be gone: a new name alone makes it again
        if image is None and name in had and was.get("image_name") == i["image"]:
            image = {"volid": was["image"]}
        if image is None:
            no(f"{site}.yml", "image", f"instances.{name}.image: {site} does not offer {i['image']} "
               f"(it offers {', '.join(images.names(o, r['tenant']['name']))})")
            continue
        if "disk" in image and i["disk"] < images.gib(image):
            no(f"{site}.yml", "disk", f"instances.{name}.disk: {i['disk']}G is less than {i['image']}'s, {images.gib(image)}G: a disk does not shrink")
            continue
        vmid = int(f"{octet}{number:03d}{nn:02d}")
        mac = hashlib.sha256(f"{site}/{vmid}".encode()).hexdigest()[:10]
        made[name] = {
            "vm_id": vmid,
            # Proxmox gives the guest the name before the dot as its hostname
            "vm_name": f"{name}.{r['tenant']['name']}",
            "node": nodes[(number + nn) % len(nodes)],
            "cores": i["cores"], "memory": i["memory"], "disk": i["disk"], "running": i["running"],
            "image_name": i["image"], "image": image["volid"],
            "address": f"{subnet.network_address + FIRST_HOST + nn}/24",
            "mac": ":".join(["02"] + [mac[j:j + 2] for j in range(0, 10, 2)]).upper(),
        }
        if not i["tenant_keys"]:
            made[name]["tenant_keys"] = False
        if i["key"]:
            made[name]["ssh_public_key"] = i["key"]
        if i["console"]:
            made[name]["console_user"], hashes[name] = i["console"]["user"], i["console"]["hash"]
    if files.problems:
        return None
    vnet, gateway = f"t{vni}", str(subnet.network_address + 1)
    return {
        "ref": r["ref"], "tenant": r["tenant"]["name"], "site": site, "number": number,
        "endpoint": o["api"]["endpoint"], "insecure": bool(o["api"].get("insecure")),
        "pool": f"{o['account']['pool']}/{r['tenant']['name']}",
        "zone": o["zone"]["id"], "vnet": vnet, "vni": vni, "cidr": str(subnet), "gateway": gateway,
        "mtu": o["mtu"]["bytes"], "dns": files.dns.get(site) or ([gateway] if (o.get("dns") or {}).get("resolver") == "gateway" else r["dns"]),
        "cpu": o["cpu"]["type"], "datastore": o["storage"]["id"],
        "ssh_keys": r["tenant"].get("ssh_keys") or [], "instances": made,
        # apart from the rest, so that OpenTofu is told they are secret (sh/tofu.sh)
        "console": hashes, "numbers": {**had, **given},
        "quota": files.at(site),
        "leg": f"{{name: {r['tenant']['name']}, bridge: {vnet}, cidr: {subnet}, vip: 1, first: 2}}",
    }


def update(r):
    """The files with a quota (some of its numbers) or the whole list of keys changed. Of what is wrong
    then, over is what the change asks too little for, [what, why]; problems is what stops it; left,
    what was wrong before and is another matter. want is the changed file, whole."""
    u, before = r.pop("update"), Files(r).problems
    # keys: all there are to be; none: that there are to be none
    site, quota, keys, none = u["site"], u["quota"], list(dict.fromkeys(u["keys"])), bool(u.get("none"))
    tenant = r["tenant"] if isinstance(r["tenant"], dict) else {}
    doc = (r["sites"][site] or {}) if site else tenant
    had = doc.get("quota") if isinstance(doc.get("quota"), dict) else {}
    # a site's own quota is all of it: what is not said is what holds there now
    now = had or tenant.get("quota") or {}
    want, changed = dict(doc), []

    def was(k):
        default = {STATICS: STATICS_DEFAULT, IMAGES: IMAGES_DEFAULT, STORAGE: f"{STORAGE_DEFAULT}G"}
        return now.get(k, (tenant.get("quota") or {}).get(k, default[k]) if k in default else "none")

    if quota:
        want["quota"] = {**now, **quota}
        changed += [f"{k}{' at ' + site if site else ''}: {was(k)} -> {v}" for k, v in quota.items() if was(k) != v or k not in now]
        if site and not had and not changed:
            changed = [f"quota at {site}: its own, as tenant.yml's is now"]
    old = doc.get("ssh_keys") or []
    if keys or none:
        # those that stay in their places, then the new
        want["ssh_keys"] = [k for k in old if k in keys] + [k for k in keys if k not in old]
        if want["ssh_keys"] != old:
            changed.append(f"ssh keys: {len(old)} -> {len(want['ssh_keys'])}")
    r = {**r, "sites": {**r["sites"], site: want}} if site else {**r, "tenant": want}
    files, over, left, stop = Files(r), [], [], []
    for p in files.problems:
        m = re.match(r"over the quota at ([^:]+): ([a-z_]+): ", p[2])
        if m and m[2] in quota and (m[1] == site if site else m[1] not in files.own):
            over.append([m[2], p[2]])
        elif none and p not in before and ".ssh_public_key: nobody could log in" in p[2]:
            over.append(["no_keys", p[2]])
        elif p in before and p[1] in ("quota", "ssh_keys"):
            left.append(p[2])
        else:
            stop.append(p)
    return {"problems": stop, "over": over, "left": left, "want": want, "changed": changed,
            "keyed": bool(keys or none) and want["ssh_keys"] != old, "keys": len(want.get("ssh_keys") or []) if not site
            else len(tenant.get("ssh_keys") or []), "quota": want.get("quota") or now,
            "own": sorted(files.own) if quota and not site else []}


def main(what, r):
    if what == "update":
        return update(r)
    files = Files(r)
    out = {"problems": files.problems}
    if not files.problems:
        if r["site"] in files.used:
            used, quota = files.used[r["site"]], files.at(r["site"])
            out["sums"] = [[k, said(k, used[k]), said(k, quota[k])] for k in (*QUOTA, STATICS)]
            out["sums"].append([STORAGE, said("disk", used[STORAGE]), said("disk", quota[STORAGE])])
            out["images"] = quota[IMAGES]
        if what == "build":
            if r["site"] not in files.instances:
                files.no(f"{r['site']}.yml", "file", "not there")
            else:
                out["model"] = build(r, files)
    return out


if __name__ == "__main__":
    if sys.argv[1] == "key":
        print(key_problem(sys.stdin.read().removesuffix("\n")))
        sys.exit()
    print(json.dumps(main(sys.argv[1], json.load(sys.stdin))))
