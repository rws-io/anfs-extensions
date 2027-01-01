"""What a site gives a tenant operator (cim cluster offer), and the checks of it (cim cluster
test): cluster.yml's tenants: against the cluster's API, read from here with cim's token, and with
ctm's where the right is ctm's to prove. The standard library only. Changes nothing.

  offer.py offer|test < request.json

The request (sh/offer.sh): {site, endpoint, insecure, members, token_file, ctm_token_file, zone,
range, mtu, cpu, storage, images, own_images, lan, buckets, dns, vxlan: {ok, why}, only}. The tokens are read from their files,
here, and are never in an argument, the output or an error.

offer prints the offer, one JSON object. Every item has ok, and why when it is not:
  api         endpoint, insecure (its certificate is not checked)
  account     token_id, token_file (0600, on this host), pool: ctm's VMs are made in it, or in a
              pool below it (ctm/<tenant>)
  zone        id, type vxlan, nodes
  range       cidr: the tenants' addresses are out of it
  mtu         bytes, for the tenants' VMs
  cpu         type: one every node has, so that a VM starts on any of them
  images      storage (every node reads it), images: [{name, volid}], for a disk's import_from: the site's.
              own, where tenants may save images of their own (cim cluster image create): theirs, [{owner,
              name, volid, disk, size, created}], bytes and epoch. Never among images, so that one who does not
              know of them cannot take another's for the site's
  storage     id: the VMs' disks
  vxlan       port: the nodes take it from each other alone (as the cluster's last test found)
  buckets     storage for tenants, S3's protocol: endpoint and region (a bucket is <bucket>.<domain>),
              address and port (where it answers now), admin (Garage's admin API), token_file (ctm's, 0600,
              on this host), admin_certificate (the one the admin port has, a file), certificate (site:
              one that clients know; own: cim's), limit (bytes, of all buckets together), count (buckets
              there are). offered: false at a site whose NAS declares none
  dns         a DNS server for tenants' domains: api (PowerDNS's, by a proxy), token_file (this site's, 0600, on this host),
              certificate (the server's, a file), server and port (where names are answered), nameservers, catalog,
              parents (what a tenant's domain is under), reserved (never a tenant's), resolver (gateway: the tenants' routers answer for names; else empty), count (zones there are, of every
              site). offered: false at a site with no tenant-dns service
  front_door  offered: false until cim has one
and ok: every item that is offered is ok.

only: api, images, buckets or dns, asks that item alone: the cluster's API for api and images, and nothing of it for the
others. api alone is the way in, for one who only reads: it has the account's token_id and token_file too. The offer then has only: <it>, and every
other item is asked: false, ok: false and why, none of its facts; ok for the whole is false, as it is not known.

test prints a line per item instead; it fails (1) on
what the cluster layer makes. The images are the NAS's, a service that comes after the cluster:
said, and its own test's to fail.
"""
import http.client
import json
import re
import ssl
import sys
import urllib.parse

POOL = "ctm"
# a tenant's own image: its file's name, as image-node.py writes it
OWN, OWN_FILE = "ctm.", re.compile(r"ctm\.([a-z][a-z0-9-]*)\.([a-z][a-z0-9-]*)\.qcow2")
# qemu-server's CPUConfig.pm: each type's flags, as /proc/cpuinfo names them
V2 = {"popcnt", "pni", "sse4_1", "sse4_2", "ssse3"}
V2_AES = V2 | {"aes"}
V3 = V2_AES | {"avx", "avx2", "bmi1", "bmi2", "f16c", "fma", "abm", "movbe", "xsave"}
V4 = V3 | {"avx512f", "avx512bw", "avx512cd", "avx512dq", "avx512vl"}
CPUS = {"x86-64-v2": V2, "x86-64-v2-AES": V2_AES, "x86-64-v3": V3, "x86-64-v4": V4}
# what the cluster layer makes: cim cluster test fails on these alone
BUCKETS = ("endpoint", "domain", "region", "address", "port", "admin", "token_file", "admin_certificate", "certificate", "limit")
DNS = ("api", "token_file", "certificate", "server", "port", "nameservers", "catalog", "parents", "reserved", "resolver")
CLUSTER = ("api", "account", "zone", "range", "mtu", "cpu", "storage")
ITEMS = ("api", "account", "zone", "range", "mtu", "cpu", "images", "storage", "vxlan", "front_door", "buckets", "dns")


class No(Exception):
    """An answer that is not one: the reason, a person's words; code, the API's (0: no answer)."""

    def __init__(self, why, code=0):
        super().__init__(why)
        self.code = code


class Api:
    def __init__(self, endpoint, insecure, token_file, who):
        self.base = endpoint.rstrip("/") + "/api2/json"
        self.wait = 10
        at = urllib.parse.urlsplit(self.base)
        self.host, self.port, self.path, self.link = at.hostname, at.port, at.path, None
        self.kind, self.ctx = http.client.HTTPConnection, None
        if at.scheme == "https":
            # the host's list of authorities is read only to be used
            self.kind, self.ctx = http.client.HTTPSConnection, ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT) if insecure else ssl.create_default_context()
            if insecure:
                self.ctx.check_hostname = False
                self.ctx.verify_mode = ssl.CERT_NONE
        self.who = who
        try:
            with open(token_file) as f:
                self.token = f.readline().strip()
        except OSError:
            self.token = ""

    def ask(self, how, path, body=None, more=None):
        """The answer's status, its words and its body. What is read is asked on one connection; that one may have been
        closed meanwhile, so it is asked once more on a new one. What changes something is sent on a new one, and once."""
        kept = self.link if how == "GET" else None
        link, self.link = kept or self.kind(self.host, self.port, timeout=self.wait, **({"context": self.ctx} if self.ctx else {})), None
        try:
            link.request(how, self.path + path, body=body, headers={"Authorization": f"PVEAPIToken={self.token}", **(more or {})})
            a = link.getresponse()
            said = a.status, a.reason, a.read()
        except (OSError, http.client.HTTPException) as e:
            link.close()
            if kept and not isinstance(e, TimeoutError):
                return self.ask(how, path, body, more)
            raise
        self.link = link
        return said

    def get(self, path):
        if not self.token:
            raise No(f"cim keeps no token for {self.who} (cim cluster apply makes it)")
        try:
            code, _, said = self.ask("GET", path)
            if code >= 300:
                raise No(f"GET {path} as {self.who}: {code}", code)
            return json.loads(said).get("data")
        except (OSError, ValueError, http.client.HTTPException) as e:
            raise No(f"{self.base} does not answer ({str(e) or type(e).__name__})") from None


def item(check, **facts):
    """An item of the offer: its facts, then ok and why, from check() (more facts, or No)."""
    try:
        facts.update(check() or {})
        return {**facts, "ok": True}
    except No as e:
        return {**facts, "ok": False, "why": str(e)}


def words(v):
    if isinstance(v, str):
        v = v.replace(";", ",").replace(" ", ",").split(",")
    return sorted(str(x) for x in v or [] if str(x))


def part(r, asked):
    """The offer with one item asked; none of the others is said to be ok, or not to be offered."""
    why = f"not asked: this is the offer's {r['only']} alone (--only {r['only']})"
    return {"site": r["site"], "only": r["only"], **{k: {"asked": False, "ok": False, "why": why} for k in ITEMS},
            r["only"]: asked, "ok": False, "why": why}


def stored(b):
    """The storage for tenants: b is what its entry published."""
    import urllib.request
    def asked():
        if not b.get("admin"):
            raise No(f"{b['entry']} declares buckets and is not applied with them (cim service apply {b['entry']})")
        try:
            with open(b["token_file"]) as f:
                token = f.readline().strip()
            req = urllib.request.Request(b["admin"] + "/v2/ListBuckets", headers={"Authorization": f"Bearer {token}"})
            with urllib.request.urlopen(req, timeout=10, context=ssl.create_default_context(cafile=b["admin_certificate"])) as a:
                return {"count": len(json.load(a))}
        except urllib.error.HTTPError as e:
            raise No(f"Garage refuses ctm's token at {b['admin']}: {e.code} (cim service apply {b['entry']})") from None
        except (OSError, ValueError) as e:
            raise No(f"no answer from the buckets at {b['admin']}: {getattr(e, 'reason', None) or e} (cim service test {b['entry']})") from None
    if not b:
        return {"offered": False, "ok": False, "why": "the site's NAS has no buckets (services.yml: the truenas entry's buckets)"}
    return item(asked, **{k: b.get(k) for k in BUCKETS})


def named(d):
    """The DNS server for tenants: d is what its entry published."""
    import urllib.request
    def asked():
        if not d.get("api"):
            raise No(f"{d['entry']} is not applied (cim service apply {d['entry']})")
        try:
            with open(d["token_file"]) as f:
                token = f.readline().strip()
            req = urllib.request.Request(d["api"] + "/api/v1/servers/localhost/zones", headers={"X-API-Key": token})
            with urllib.request.urlopen(req, timeout=10, context=ssl.create_default_context(cafile=d["certificate"])) as a:
                return {"count": len(json.load(a))}
        except urllib.error.HTTPError as e:
            raise No(f"the DNS server at {d['api']} refuses this site's token: {e.code} (cim service test {d['entry']})") from None
        except (OSError, ValueError) as e:
            raise No(f"no answer from the DNS server at {d['api']}: {getattr(e, 'reason', None) or e} (cim service test {d['entry']})") from None
    if not d:
        return {"offered": False, "ok": False, "why": "the site has no DNS for tenants (services.yml: a tenant-dns entry)"}
    return item(asked, **{k: d.get(k) for k in DNS})


def offer(r):
    cim = Api(r["endpoint"], r["insecure"], r["token_file"], "cim@pve!cim")
    ctm = Api(r["endpoint"], r["insecure"], r["ctm_token_file"], "ctm@pve!ctm")
    members, zone = r["members"], r["zone"]

    def api():
        ctm.get("/version")

    def account():
        """ctm's token has its pool, and is refused every VM that is not in it."""
        perms = ctm.get("/access/permissions") or {}
        if not (perms.get(f"/pool/{POOL}") or {}).get("VM.Allocate"):
            raise No(f"ctm's token cannot make a VM in the pool {POOL} (cim cluster apply)")
        # a guest's pool is said only to who may audit it: ctm, not cim
        seen = {v.get("vmid"): str(v.get("pool") or "") for v in ctm.get("/cluster/resources?type=vm") or []}
        others = [v for v in cim.get("/cluster/resources?type=vm") or []
                  if v.get("type", "qemu") in ("qemu", "lxc")
                  and seen.get(v.get("vmid"), "").split("/")[0] != POOL]
        for v in others:
            what = f"{v.get('type', 'qemu')} {v['vmid']} ({v.get('name', '')}), which is not in its pool"
            if v["vmid"] in seen:
                raise No(f"ctm's token is shown {what}")
            try:
                ctm.get(f"/nodes/{v['node']}/{v.get('type', 'qemu')}/{v['vmid']}/config")
            except No as e:
                if e.code == 403:
                    continue
                raise No(f"whether ctm's token reads {what}, is not known: {e}") from None
            raise No(f"ctm's token reads {what}")
        return {"refused": len(others)}

    def running():
        z = next((z for z in cim.get("/cluster/sdn/zones?running=1") or [] if z.get("zone") == zone), None)
        if z is None:
            raise No(f"no zone {zone} is applied in the cluster (cim cluster apply)")
        return z

    def zone_():
        z = running()
        if z.get("type") != "vxlan":
            raise No(f"zone {zone} is of type {z.get('type')}, not vxlan")
        away = [m for m in members
                if not any(x.get("zone") == zone and x.get("status") == "available"
                           for x in cim.get(f"/nodes/{m}/sdn/zones") or [])]
        if away:
            raise No(f"zone {zone} is not available on {', '.join(away)}")

    def range_():
        import ipaddress    # the whole offer's alone, as it takes its time to load
        try:
            net = ipaddress.ip_network(r["range"])
        except ValueError:
            raise No(f"tenant_supernet {r['range'] or '(none)'} is not a network (group_vars/all.yml)") from None
        for lan in r["lan"]:
            if net.overlaps(ipaddress.ip_network(lan, strict=False)):
                raise No(f"tenant_supernet {net} overlaps the site's own {lan}")

    def mtu():
        have = running().get("mtu")
        if str(have) != str(r["mtu"]):
            raise No(f"zone {zone} has mtu {have or 'unset'}, not {r['mtu']}")

    def cpu():
        for m in members:
            flags = set(((cim.get(f"/nodes/{m}/status") or {}).get("cpuinfo") or {}).get("flags", "").split())
            lacks = sorted(CPUS[r["cpu"]] - flags)
            if lacks:
                raise No(f"{m}'s processor is no {r['cpu']}: it lacks {', '.join(lacks)}")

    def store(sid, content):
        for m in members:
            s = cim.get(f"/nodes/{m}/storage/{sid}/status") or {}
            if not int(s.get("active") or 0):
                raise No(f"storage {sid} is not active on {m}")
            if content not in words(s.get("content")):
                raise No(f"storage {sid} does not hold {content} (it holds {', '.join(words(s.get('content'))) or 'nothing'})")

    def images():
        store(r["images"], "import")
        vols = cim.get(f"/nodes/{members[0]}/storage/{r['images']}/content?content=import") or []
        have = sorted(v["volid"] for v in vols if not v["volid"].split("/", 1)[-1].startswith(OWN))
        if not have:
            raise No(f"storage {r['images']} holds no image (services.yml: the share's images)")
        out = {"images": [{"name": v.rsplit("/", 1)[-1].rsplit(".", 1)[0], "volid": v} for v in have]}
        if r.get("own_images"):
            out["own"] = []
            for v in sorted(vols, key=lambda v: v["volid"]):
                m = OWN_FILE.fullmatch(v["volid"].split("/", 1)[-1])
                if not m:
                    continue
                # the list has the file's size alone; the disk's is said of one by itself
                try:
                    disk = cim.get(f"/nodes/{members[0]}/storage/{r['images']}/content/{urllib.parse.quote(v['volid'], safe='')}")["size"]
                except No:
                    continue    # removed since the list was made
                out["own"].append({"owner": m[1], "name": m[2], "volid": v["volid"], "disk": disk, "size": v.get("size"), "created": v.get("ctime")})
        return out

    def images_():
        if not r["images"]:
            return {"offered": False, "ok": False, "why": "cluster.yml's tenants names no images storage"}
        return item(images, storage=r["images"], images=[])

    alone = {"api": lambda: item(api, endpoint=r["endpoint"], insecure=r["insecure"], token_id="ctm@pve!ctm", token_file=r["ctm_token_file"]), "images": images_, "buckets": lambda: stored(r["buckets"]), "dns": lambda: named(r["dns"])}
    if r.get("only"):
        return part(r, alone[r["only"]]())
    out = {
        "site": r["site"],
        "api": item(api, endpoint=r["endpoint"], insecure=r["insecure"]),
        "account": item(account, token_id="ctm@pve!ctm", token_file=r["ctm_token_file"], pool=POOL),
        "zone": item(zone_, id=zone, type="vxlan", nodes=members),
        "range": item(range_, cidr=r["range"]),
        "mtu": item(mtu, bytes=r["mtu"]),
        "cpu": item(cpu, type=r["cpu"]),
        "images": images_(),
        "storage": item(lambda: store(r["storage"], "images"), id=r["storage"]),
        "vxlan": {"port": 4789, **r["vxlan"]},
        "front_door": {"offered": False, "ok": False, "why": "cim has no front door yet"},
        "buckets": alone["buckets"](),
        "dns": alone["dns"](),
    }
    out["ok"] = all(v["ok"] for v in out.values() if isinstance(v, dict) and v.get("offered", True))
    return out


SAYS = {
    "api": "the API takes ctm's token at {endpoint}",
    "account": "ctm's token has the pool {pool}, and is refused the {refused} other guests",
    "zone": "the tenants' zone {id} is available on every node",
    "range": "the tenants' range {cidr} is clear of the site's networks",
    "mtu": "the tenants' mtu is {bytes}",
    "cpu": "every node has the CPU type {type}",
    "images": "every node reads the images on {storage}",
    "storage": "every node has {id} for the tenants' disks",
    "buckets": "ctm's token is taken by the buckets at {endpoint}",
    "dns": "this site's token is taken by the DNS server at {api}",
}


def test(out):
    failed = False
    for name, says in SAYS.items():
        v = out[name]
        if v["ok"]:
            print(f"  ok: {says.format(**v)}")
        elif not v.get("offered", True):
            print(f"  not offered: {name}: {v['why']}")
        elif name in CLUSTER:
            print(f"  not ok: the offer's {name}: {v['why']}")
            failed = True
        else:
            print(f"  not yet: the offer's {name}: {v['why']} (a service's: not the cluster's to fail)")
    print(f"  not offered: front_door: {out['front_door']['why']}")
    return 1 if failed else 0


if __name__ == "__main__":
    request = json.load(sys.stdin)
    made = offer(request)
    if sys.argv[1] == "test":
        sys.exit(test(made))
    print(json.dumps(made, indent=2))
