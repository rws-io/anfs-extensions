"""What of a tenant is in Proxmox, read with ctm's own token. The standard library only. Changes
nothing.

  pve.py taken < request.json   of what a plan would create, what is there already
  pve.py test  < request.json   what runs, against the tenant's files and its quota
  pve.py extra < request.json   what is in the tenant's pool and not ctm's (removal waits for it)
  pve.py left  < request.json   what of the tenant is still there
  pve.py live  < request.json   the guests in its pool, as they are now: <VM ID>, ok, <status> <node>

The request (sh/pve.sh): {endpoint, insecure, token_file, model, create: [<address>...]}. The token
is read from its file here, and is never in an argument, the output or an error.

A line per finding on stdout: <thing> TAB ok|failed TAB <detail>. Exit 0 when every one is ok, 1
when one is not, 2 when the cluster could not be asked.
"""
import json
import ssl
import sys
import urllib.error
import urllib.parse
import urllib.request


class No(Exception):
    def __init__(self, why, code=0):
        super().__init__(why)
        self.code = code


class Api:
    def __init__(self, r, wait=20):
        self.wait = wait
        self.base = r["endpoint"].rstrip("/") + "/api2/json"
        self.ctx = ssl.create_default_context()
        if r["insecure"]:
            self.ctx.check_hostname = False
            self.ctx.verify_mode = ssl.CERT_NONE
        try:
            with open(r["token_file"]) as f:
                self.token = f.readline().strip()
        except OSError as e:
            raise No(f"ctm's token does not read: {r['token_file']}: {e.strerror}") from None

    def get(self, path):
        req = urllib.request.Request(self.base + path, headers={"Authorization": f"PVEAPIToken={self.token}"})
        try:
            with urllib.request.urlopen(req, timeout=self.wait, context=self.ctx) as a:
                return json.load(a).get("data")
        except urllib.error.HTTPError as e:
            raise No(f"GET {path}: {e.code}", e.code) from None
        except (OSError, ValueError) as e:
            raise No(f"{self.base} does not answer ({getattr(e, 'reason', None) or type(e).__name__})") from None


def pool(api, name):
    """The pool's members, or None: there is no such pool."""
    have = next((p for p in api.get("/pools") or [] if p.get("poolid") == name), None)
    if have is None:
        return None
    got = api.get(f"/pools?poolid={urllib.parse.quote(name, safe='')}") or [{}]
    return [m for m in got[0].get("members") or [] if m.get("type") in ("qemu", "lxc")]


def taken(api, r):
    m, create = r["model"], set(r["create"])
    if "pool" in create and pool(api, m["pool"]) is not None:
        yield f"pool {m['pool']}", False, "in Proxmox already, and not in ctm's state"
    if "network" in create:
        for v in api.get("/cluster/sdn/vnets") or []:
            if v.get("vnet") == m["vnet"] or (v.get("zone") == m["zone"] and str(v.get("tag")) == str(m["vni"])):
                yield f"network {v['vnet']}", False, f"in Proxmox already (VNI {v.get('tag')}), and not in ctm's state"
    for name, i in m["instances"].items():
        if f"instance {name}" not in create:
            continue
        try:
            # answers for a VM ctm may not see too
            api.get(f"/cluster/nextid?vmid={i['vm_id']}")
        except No as e:
            if e.code != 400:
                raise
            yield f"instance {name}", False, f"VM ID {i['vm_id']} is another guest's already"


def options(v):
    return dict(p.split("=", 1) for p in str(v or "").split(",") if "=" in p)


def test(api, r):
    m = r["model"]
    have = pool(api, m["pool"])
    if have is None:
        yield f"pool {m['pool']}", False, "not made (ctm apply)"
        return
    yield f"pool {m['pool']}", True, ""
    yield from network(api, m)
    ours = {i["vm_id"]: n for n, i in m["instances"].items()}
    there = {v["vmid"]: v for v in have}
    for vmid, name in ours.items():
        if vmid not in there:
            yield f"instance {name}", False, f"VM {vmid} is not in the pool (ctm apply)"
        else:
            wrong = instance(api, m, m["instances"][name], there[vmid])
            yield f"instance {name}", not wrong, "; ".join(wrong) or m["instances"][name]["address"].split("/")[0]
    for v in have:
        if v["vmid"] not in ours:
            yield f"{v['type']} {v['vmid']}", False, f"{v.get('name', '')}: in the pool, not in the tenant's files"
    # as Proxmox counts what is there, whoever made it
    q = m["quota"]
    for k, n, most in (("instances", len(have), q["instances"]),
                       ("cores", sum(int(v.get("maxcpu") or 0) for v in have), q["cores"]),
                       ("memory", sum(int(v.get("maxmem") or 0) for v in have) >> 20, q["memory"]),
                       ("disk", sum(int(v.get("maxdisk") or 0) for v in have) >> 30, q["disk"])):
        unit = {"memory": "M", "disk": "G"}.get(k, "")
        yield f"quota {k}", n <= most, f"{n}{unit} of {most}{unit}"


def network(api, m):
    thing = f"network {m['vnet']}"
    v = next((v for v in api.get("/cluster/sdn/vnets") or [] if v.get("vnet") == m["vnet"]), None)
    if v is None:
        yield thing, False, "not made (ctm apply)"
        return
    wrong = []
    if v.get("zone") != m["zone"] or str(v.get("tag")) != str(m["vni"]):
        wrong.append(f"zone {v.get('zone')}, VNI {v.get('tag')}, not {m['zone']}, {m['vni']}")
    if not any(x.get("vnet") == m["vnet"] for x in api.get("/cluster/sdn/vnets?running=1") or []):
        wrong.append("declared, not applied on the nodes")
    if not any(s.get("cidr") == m["cidr"] for s in api.get(f"/cluster/sdn/vnets/{m['vnet']}/subnets") or []):
        wrong.append(f"no subnet {m['cidr']}")
    yield thing, not wrong, "; ".join(wrong) or m["cidr"]


def instance(api, m, i, v):
    wrong = []
    if v.get("status") != "running":
        wrong.append(f"{v.get('status')}, not running")
    c = api.get(f"/nodes/{v['node']}/qemu/{v['vmid']}/config") or {}
    for what, has, want in (("cores", str(c.get("cores")), str(i["cores"])),
                            ("memory", options(f"current={c.get('memory')}").get("current"), str(i["memory"])),
                            ("network", options(c.get("net0")).get("bridge"), m["vnet"]),
                            ("address", options(c.get("ipconfig0")).get("ip"), i["address"])):
        if has != want:
            wrong.append(f"{what} {has}, not {want}")
    more = sorted(k for k in c if k.startswith("net") and k[3:].isdigit() and k != "net0")
    if more:
        wrong.append(f"another network card: {', '.join(more)}")
    return wrong


def extra(api, r):
    ours = {i["vm_id"] for i in r["model"]["instances"].values()} | set(r.get("made") or [])
    for v in pool(api, r["model"]["pool"]) or []:
        if v["vmid"] not in ours:
            yield f"{v['type']} {v['vmid']}", False, f"{v.get('name', '')}: in the pool, not made by ctm"


def left(api, r):
    m = r["model"]
    have = pool(api, m["pool"])
    if have is not None:
        yield f"pool {m['pool']}", False, "still there"
    for q in ("", "?running=1"):
        if any(v.get("vnet") == m["vnet"] for v in api.get(f"/cluster/sdn/vnets{q}") or []):
            yield f"network {m['vnet']}", False, "still on the nodes" if q else "still there"
    ids = {i["vm_id"] for i in m["instances"].values()} | set(r.get("made") or [])
    for v in api.get("/cluster/resources?type=vm") or []:
        if v.get("vmid") in ids:
            yield f"VM {v['vmid']}", False, "still there"


def live(api, r):
    for v in pool(api, r["model"]["pool"]) or []:
        yield v["vmid"], True, f"{v.get('status')} {v.get('node')}"


if __name__ == "__main__":
    bad = 0
    try:
        req, what = json.load(sys.stdin), sys.argv[1]
        # how things are now is asked by a page that waits
        api = Api(req, 4 if what == "live" else 20)
        for thing, ok, detail in {"taken": taken, "test": test, "extra": extra, "left": left, "live": live}[what](api, req):
            print(f"{thing}\t{'ok' if ok else 'failed'}\t{detail}")
            bad |= not ok
    except No as e:
        print(e, file=sys.stderr)
        sys.exit(2)
    sys.exit(bad)
