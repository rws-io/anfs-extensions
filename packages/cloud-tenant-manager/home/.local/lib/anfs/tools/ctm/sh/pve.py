"""What of a tenant is in Proxmox, read with ctm's own token, and an instance's power. The standard
library only. Changes nothing but in power.

  pve.py taken < request.json   of what a plan would create, what is there already
  pve.py test  < request.json   what runs, against the tenant's files and its quota
  pve.py extra < request.json   what is in the tenant's pool and not ctm's (removal waits for it)
  pve.py left  < request.json   what of the tenant is still there
  pve.py live  < request.json   the guests in its pool, as they are now: <VM ID>, ok, <status> <node>
  pve.py power < request.json   one guest of its pool shut down, started or restarted:
                                <VM ID>, ok, <status> <asked, or same: it was so already> <more>
                                <VM ID>, failed, <code> <why>: pending (not in the pool), stopped
                                (a restart of one that does not run), unresponsive (the guest did
                                not react to its power button), refused (it ended otherwise),
                                unknown (it was asked, and what came of it could not be)

The request (tenant.sh): {endpoint, insecure, token_file, model, create: [<address>...]}, and for
power: vmid, how (down, force, up, restart), wait (the seconds a guest has to shut down). The token
is read from its file here, and is never in an argument, the output or an error.

A line per finding on stdout: <thing> TAB ok|failed TAB <detail>. Exit 0 when every one is ok, 1
when one is not, 2 when the cluster could not be asked.
"""
import http.client
import json
import re
import ssl
import sys
import time
import urllib.parse


class No(Exception):
    def __init__(self, why, code=0):
        super().__init__(why)
        self.code = code


class Api:
    def __init__(self, r, wait=20):
        self.wait = wait
        self.base = r["endpoint"].rstrip("/") + "/api2/json"
        insecure = r["insecure"]
        at = urllib.parse.urlsplit(self.base)
        self.host, self.port, self.path, self.link = at.hostname, at.port, at.path, None
        self.kind, self.ctx = http.client.HTTPConnection, None
        if at.scheme == "https":
            # the host's list of authorities is read only to be used
            self.kind, self.ctx = http.client.HTTPSConnection, ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT) if insecure else ssl.create_default_context()
            if insecure:
                self.ctx.check_hostname = False
                self.ctx.verify_mode = ssl.CERT_NONE
        try:
            with open(r["token_file"]) as f:
                self.token = f.readline().strip()
        except OSError as e:
            raise No(f"ctm's token does not read: {r['token_file']}: {e.strerror}") from None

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
        return self.call("GET", path)

    def call(self, how, path, form=None):
        try:
            code, reason, said = self.ask(how, path, *(() if form is None else (urllib.parse.urlencode(form).encode(),
                                                                                {"Content-Type": "application/x-www-form-urlencoded"})))
            if code >= 300:
                raise No(f"{how} {path}: {code}" + (f" {words(reason)}" if how != "GET" else ""), code)
            return json.loads(said).get("data")
        except (OSError, ValueError, http.client.HTTPException) as e:
            raise No(f"{self.base} does not answer ({str(e) or type(e).__name__})") from None


def words(v):
    """Proxmox's own words, on one line of ours."""
    return re.sub(r"\s+", " ", str(v)).strip()


def pool(api, name):
    """The pool's members, or None: there is no such pool."""
    have = next((p for p in api.get("/pools") or [] if p.get("poolid") == name), None)
    if have is None:
        return None
    got = api.get(f"/pools?poolid={urllib.parse.quote(name, safe='')}") or [{}]
    return [m for m in got[0].get("members") or [] if m.get("type") in ("qemu", "lxc")]


def status(api, v, silent=None):
    """How a guest of the pool's is, asked of its node: the pool has what the node last told the cluster,
    seconds old. The pool's word, when the node is not there to ask. silent: the nodes that gave no answer,
    not asked again."""
    said, node = v.get("status"), v.get("node")
    if said not in ("running", "stopped") or silent is not None and node in silent:
        return said
    try:
        return (api.get(f"/nodes/{node}/{v['type']}/{v['vmid']}/status/current") or {}).get("status") or said
    except No as e:
        if silent is not None and not 0 < e.code < 590:
            silent.add(node)
        return said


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


def gib(v):
    """A disk's size as Proxmox writes it (20G, 20480M), in GiB."""
    m = re.fullmatch(r"([0-9]+)([MGT])", str(v or ""))
    return int(m[1]) * {"M": 1, "G": 1024, "T": 1 << 20}[m[2]] / 1024 if m else None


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
    want, is_ = "running" if i["running"] else "stopped", status(api, v)
    if is_ != want:
        wrong.append(f"{is_}, not {want}")
    c = api.get(f"/nodes/{v['node']}/qemu/{v['vmid']}/config") or {}
    for what, has, want in (("cores", str(c.get("cores")), str(i["cores"])),
                            ("memory", options(f"current={c.get('memory')}").get("current"), str(i["memory"])),
                            ("network", options(c.get("net0")).get("bridge"), m["vnet"]),
                            ("address", options(c.get("ipconfig0")).get("ip"), i["address"])):
        if has != want:
            wrong.append(f"{what} {has}, not {want}")
    disk = gib(options(c.get("virtio0")).get("size"))
    if disk is not None and disk != i["disk"]:
        wrong.append(f"disk {disk:g}G, not {i['disk']}G")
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
    silent = set()
    for v in pool(api, r["model"]["pool"]) or []:
        yield v["vmid"], True, f"{status(api, v, silent)} {v.get('node')}"


def until(api, at, status, wait):
    """The guest's status, once it is this one or the seconds are over."""
    end = time.monotonic() + wait
    while (now := (api.get(f"{at}/status/current") or {}).get("status")) != status and time.monotonic() < end:
        time.sleep(0.5)
    return now


LONG = "its task has not ended"


def task(api, node, upid, wait):
    """How a task of Proxmox's ended, in its words; None: well. It may outlast the wait."""
    end = time.monotonic() + wait
    while time.monotonic() < end:
        t = api.get(f"/nodes/{node}/tasks/{urllib.parse.quote(str(upid), safe='')}/status") or {}
        if t.get("status") == "stopped":
            said = words(t.get("exitstatus"))
            return None if said == "OK" or said.startswith("WARNINGS") else said
        time.sleep(0.5)
    return LONG


def power(api, r):
    vmid, how, wait = r["vmid"], r["how"], r["wait"]
    # the tenant's own pool and nothing else is looked in
    v = next((v for v in pool(api, r["model"]["pool"]) or [] if v["vmid"] == vmid and v["type"] == "qemu"), None)
    if v is None:
        yield vmid, False, f"pending VM {vmid} is not in {r['model']['pool']}"
        return
    did, node, at, is_ = "same", v["node"], f"/nodes/{v['node']}/qemu/{vmid}", status(api, v)
    want = "stopped" if how in ("down", "force") else "running"
    if is_ not in ("running", "stopped"):
        yield vmid, False, f"refused its status is {is_}: does {node} answer?"
        return
    if how == "restart" and is_ == "stopped":
        yield vmid, False, "stopped it does not run"
        return
    if how == "restart" or is_ != want:
        # no forceStop: a guest that does not react is left running, and that is said
        call, form, most = {"down": ("shutdown", {"timeout": wait}, wait), "force": ("stop", {}, 30),
                            "up": ("start", {}, 60), "restart": ("reboot", {"timeout": wait}, wait)}[how]
        did, asked = "asked", False
        try:
            upid = api.call("POST", f"{at}/status/{call}", form)
            asked = True
            why = task(api, node, upid, most + 15)
            # a reboot's task ends when the guest is down, and Proxmox starts it then
            is_ = until(api, at, want, 0 if why else 30)
        except No as e:
            # 59x: the node behind the one that was asked did not answer it
            if not asked and 0 < e.code < 590:
                yield vmid, False, f"refused {e}"
                return
            # it may have been taken: how the guest is now tells, if that can be asked
            try:
                why, is_ = str(e), until(api, at, want, 0)
            except No:
                is_ = None
            if how == "restart" or is_ != want:
                yield vmid, False, f"unknown {e}"
                return
        if is_ != want or why and how == "restart":
            # its own words for a guest that did not go down: VM quit/powerdown failed - got timeout
            deaf = is_ == "running" and "powerdown" in (why or "")
            yield vmid, False, f"{'unknown' if why == LONG else 'unresponsive' if deaf else 'refused'} it is {is_}" + (f": {why}" if why else "")
            return
    # whether it starts with its node is the same wish, and the module's on_boot
    boot, note = int(want == "running"), ""
    try:
        if int((api.get(f"{at}/config") or {}).get("onboot") or 0) != boot:
            api.call("PUT", f"{at}/config", {"onboot": boot})
    except No as e:
        note = f" whether it starts when its node boots is not set until the next ctm apply: {e}"
    yield vmid, True, f"{want} {did}{note}"


if __name__ == "__main__":
    bad = 0
    try:
        req, what = json.load(sys.stdin), sys.argv[1]
        # how things are now is asked by a page that waits
        api = Api(req, 4 if what == "live" else 20)
        for thing, ok, detail in {"taken": taken, "test": test, "extra": extra, "left": left, "live": live, "power": power}[what](api, req):
            print(f"{thing}\t{'ok' if ok else 'failed'}\t{detail}")
            bad |= not ok
    except No as e:
        print(e, file=sys.stderr)
        sys.exit(2)
    sys.exit(bad)
