#!/usr/bin/env python3
"""A stand-in for a Proxmox cluster's API, as ctm's token sees it: HTTPS, state in one JSON file
(tests read and change it; fake-tofu.py writes it too).

  fake-pve.py <state.json> <calls.log> <cert.pem> <key.pem> <port file>

It answers what ctm's rights allow (cim's tenants.py) and 403s everything else, so a call that
needs a right ctm lacks fails here as it would there. Its idea of the rights is read from
Proxmox's API documentation, not from a cluster: what it accepts is not proof. calls.log has a
line per call: <method> <path> <status>.

A guest may be given what makes it hard to shut down: "deaf": true (its power button does nothing),
"locked": true (Proxmox's task fails), "stays": true (it does not come back from a reboot); and the state "drop": after | with (no answer from the next
call that changes a guest's power on, that call done; with: nothing answers after it either).
"""
import fcntl
import json
import re
import ssl
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, parse_qsl, unquote, urlsplit

STATE, CALLS, CERT, KEY, PORT = sys.argv[1:6]
TOKEN = "PVEAPIToken=ctm@pve!ctm=11111111-2222-3333-4444-555555555555"
ZONE, STORAGE, IMAGES = "tenants", "local-zfs", "nas-images"


class No(Exception):
    def __init__(self, code, why):
        super().__init__(why)
        self.code = code


def may(ok, why):
    if not ok:
        raise No(403, f"Permission check failed ({why})")


class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_):
        pass

    def reply(self, code, body):
        self.send_response(code, body.get("message", "OK").replace("\n", " "))
        out = json.dumps(body).encode()
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)

    def handle_any(self):
        u = urlsplit(self.path)
        path = unquote(u.path.removeprefix("/api2/json"))
        query = {k: v[0] for k, v in parse_qs(u.query).items()}
        n = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(n).decode()
        form = json.loads(raw) if raw.startswith("{") else dict(parse_qsl(raw, keep_blank_values=True))
        code, drop = 200, False
        with open(STATE, "r+") as f:
            fcntl.flock(f, fcntl.LOCK_EX)
            s = json.load(f)
            try:
                if self.headers.get("Authorization") != TOKEN:
                    raise No(401, "no ticket")
                if s.get("dropped"):
                    self.close_connection = True
                    return
                data = self.answer(s, self.command, path, query, form)
                if self.command == "POST" and "/status/" in path and "drop" in s:
                    drop, s["dropped"] = True, s.pop("drop") == "with"
                body = {"data": data}
                if self.command != "GET":
                    f.seek(0)
                    f.truncate()
                    json.dump(s, f)
            except No as e:
                code, body = e.code, {"data": None, "message": str(e)}
        with open(CALLS, "a") as c:
            c.write(f"{self.command} {path} {code}\n")
        if drop:
            self.close_connection = True
            return
        self.reply(code, body)

    do_GET = do_POST = do_PUT = do_DELETE = handle_any

    def answer(self, s, how, path, q, d):
        def m(method, pattern):
            return re.fullmatch(pattern, path) if how == method else None

        ours = {i: v for i, v in s["vms"].items() if str(v.get("pool") or "").startswith("ctm")}
        if m("GET", "/version"):
            return {"version": "9.3.1", "release": "9.3", "repoid": "x"}

        # pools: Pool.Audit and Pool.Allocate on /pool/ctm and below
        if m("GET", "/pools/?"):
            see = [p for p in s["pools"] if p == "ctm" or p.startswith("ctm/")]
            if "poolid" not in q:
                return [{"poolid": p} for p in see]
            may(q["poolid"].split("/")[0] == "ctm", "/pool, Pool.Audit")
            if q["poolid"] not in see:
                raise No(500, f"pool '{q['poolid']}' does not exist")
            return [{"poolid": q["poolid"], "comment": s["pools"][q["poolid"]], "members": [
                {"id": f"qemu/{i}", "type": "qemu", "vmid": int(i), "node": v["node"], "name": v["config"].get("name"),
                 "status": v["status"], "maxcpu": int(v["config"].get("cores", 1)),
                 "maxmem": int(v["config"].get("memory", 512)) << 20, "maxdisk": v["disk"] << 30}
                for i, v in s["vms"].items() if v.get("pool") == q["poolid"]]}]
        if m("POST", "/pools/?"):
            may(d["poolid"].startswith("ctm/"), "/pool, Pool.Allocate")
            if d["poolid"] in s["pools"]:
                raise No(500, f"create pool failed: pool '{d['poolid']}' already exists")
            s["pools"][d["poolid"]] = d.get("comment", "")
            return None
        if m("DELETE", "/pools/?"):
            may(q["poolid"].startswith("ctm/"), "/pool, Pool.Allocate")
            if any(v.get("pool") == q["poolid"] for v in s["vms"].values()):
                raise No(500, f"delete pool failed: pool '{q['poolid']}' is not empty")
            if s["pools"].pop(q["poolid"], None) is None:
                raise No(500, f"pool '{q['poolid']}' does not exist")
            return None

        # SDN: Allocate, Audit, Use on the zone and its VNets; the apply on /sdn
        sdn = s["running"] if q.get("running") == "1" and "pending" not in q else s["vnets"]
        if m("GET", "/cluster/sdn/vnets/?"):
            return [v["def"] for v in sdn.values() if v["def"]["zone"] == ZONE]
        if m("POST", "/cluster/sdn/vnets/?"):
            may(d.get("zone") == ZONE, "/sdn/zones, SDN.Allocate")
            if d["vnet"] in s["vnets"]:
                raise No(500, f"create sdn vnet object failed: sdn vnet object ID '{d['vnet']}' already defined")
            s["vnets"][d["vnet"]] = {"def": {"type": "vnet", **d, "tag": int(d["tag"])}, "subnets": {}}
            return None
        x = re.fullmatch(r"/cluster/sdn/vnets/([^/]+)(/subnets(?:/([^/]+)|/?))?", path)
        if x:
            v = s["vnets"].get(x[1])
            if v is None:
                raise No(500, f"sdn vnet object ID '{x[1]}' does not exist")
            may(v["def"]["zone"] == ZONE, "/sdn/zones, SDN.Audit")
            if x[2] is None:
                if how == "GET":
                    return v["def"]
                if how == "PUT":
                    v["def"].update({k: w for k, w in d.items() if k != "delete"})
                    return None
                if how == "DELETE":
                    if v["subnets"]:
                        raise No(500, "delete sdn vnet object failed: can't delete vnet if subnets exists")
                    del s["vnets"][x[1]]
                    return None
            sid = x[3]
            if how == "GET" and not sid:
                return list(v["subnets"].values())
            if how == "POST":
                name = f"{ZONE}-{d['subnet'].replace('/', '-')}"
                v["subnets"][name] = {"subnet": name, "cidr": d["subnet"], "type": "subnet", "vnet": x[1], "zone": ZONE,
                                      "network": d["subnet"].split("/")[0], "mask": d["subnet"].split("/")[1],
                                      **{k: w for k, w in d.items() if k not in ("subnet", "type", "vnet")}}
                return None
            if sid not in v["subnets"]:
                raise No(500, f"sdn subnet object ID '{sid}' does not exist")
            if how == "GET":
                return v["subnets"][sid]
            if how == "DELETE":
                del v["subnets"][sid]
                return None
        if m("PUT", "/cluster/sdn/?"):
            s["running"] = json.loads(json.dumps(s["vnets"]))
            return self.task("pve1", "reloadnetworkall")

        x = re.fullmatch(r"/nodes/([^/]+)/tasks/(UPID:[^/]+)/(status|log)", path)
        if x and how == "GET":
            may(x[2].endswith("ctm@pve!ctm:"), "/nodes, Sys.Audit")
            # a task that ended badly says why in its id here (a real one's has no such thing)
            i = x[2].split(":")[6]
            v, kind = s["vms"].get(i) or {}, x[2].split(":")[5]
            how = "OK"
            if v.get("locked"):
                how = f"can't lock file '/var/lock/qemu-server/lock-{i}.conf' - got timeout"
            elif v.get("deaf") and kind in ("qmshutdown", "qmreboot"):
                how = "VM quit/powerdown failed - got timeout"
            return [{"n": 1, "t": "TASK OK"}] if x[3] == "log" else {
                "status": "stopped", "exitstatus": how, "upid": x[2], "node": x[1], "user": "ctm@pve", "tokenid": "ctm",
                "type": "x", "id": "", "pid": 1, "pstart": 1, "starttime": 1}

        # guests: what is in ctm's pools, and no other
        if m("GET", "/cluster/nextid"):
            if "vmid" in q and q["vmid"] in s["vms"]:
                raise No(400, f"Parameter verification failed. vmid: VM {q['vmid']} already exists")
            return q.get("vmid", "100")
        if m("GET", "/cluster/resources"):
            return [{"id": f"qemu/{i}", "type": "qemu", "vmid": int(i), "node": v["node"], "status": v["status"],
                     "name": v["config"].get("name"), "pool": v["pool"]} for i, v in ours.items()]
        x = m("POST", "/nodes/([^/]+)/qemu/?")
        if x:
            # checked on /vms/<id>, before the VM is in its pool (qemu-server 9.2.24, API2/Qemu.pm)
            may(not d.get("tags"), f"/vms/{d['vmid']}, VM.Config.Options")
            i = str(d.pop("vmid"))
            may(str(d.get("pool", "")).startswith("ctm/") and d["pool"] in s["pools"], f"/vms/{i}, VM.Allocate")
            if i in s["vms"]:
                raise No(500, f"unable to create VM {i}: VM {i} already exists on node 'pve1'")
            for bad in ("cicustom", "ciupgrade", "args", "hookscript", "arch"):
                may(bad not in d, f"only root can set '{bad}' config")
            o = dict(p.split("=", 1) for p in d["net0"].split(",") if "=" in p)
            may(o["bridge"] in s["vnets"], f"/sdn/zones/localnetwork/{o['bridge']}, SDN.Use")
            if o["bridge"] not in s["running"]:
                raise No(500, f"bridge '{o['bridge']}' does not exist")
            disk = d["virtio0"].removeprefix("file=")
            may(disk.startswith(f"{STORAGE}:"), f"/storage, Datastore.AllocateSpace: {disk}")
            may(f"import-from={IMAGES}:import/" in disk, "/storage, Datastore.Audit")
            may(d["ide2"].removeprefix("file=").startswith(f"{STORAGE}:"), "/storage, Datastore.AllocateSpace")
            keep = [p for p in disk.split(",")[1:] if not p.startswith(("import-from=", "size=", "file="))]
            pool = d.pop("pool")
            start = d.pop("start", "0")
            c = {**d, "virtio0": ",".join([f"{STORAGE}:vm-{i}-disk-0", *keep, "size=3G"]),
                 "ide2": f"{STORAGE}:vm-{i}-cloudinit,media=cdrom", "digest": "0" * 40}
            for k in ("cores", "sockets", "onboot", "numa", "tablet", "acpi", "protection", "template", "balloon"):
                if k in c:
                    c[k] = int(c[k])
            s["vms"][i] = {"node": x[1], "pool": pool, "status": "running" if start == "1" else "stopped", "config": c, "disk": 3}
            return self.task(x[1], "qmcreate", i)
        x = re.fullmatch(r"/nodes/([^/]+)/qemu/(\d+)(/.*)?", path)
        if x:
            v, rest = ours.get(x[2]), x[3] or "/"
            may(v is not None, f"/vms/{x[2]}, VM.Audit")
            if v["node"] != x[1]:
                raise No(500, f"Configuration file 'nodes/{x[1]}/qemu-server/{x[2]}.conf' does not exist")
            if how == "GET" and rest == "/config":
                return v["config"]
            if how in ("PUT", "POST") and rest == "/config":
                for k in d.pop("delete", "").split(","):
                    v["config"].pop(k, None)
                v["config"].update({k: int(w) if k in ("cores", "sockets", "onboot") else w for k, w in d.items()})
                return self.task(x[1], "qmconfig", x[2]) if how == "POST" else None
            if how == "GET" and rest == "/status/current":
                return {"status": v["status"], "vmid": int(x[2]), "qmpstatus": v["status"], "name": v["config"].get("name"), "ha": {"managed": 0}}
            if how == "POST" and rest in ("/status/start", "/status/stop", "/status/shutdown", "/status/reboot"):
                # VM.PowerMgmt; what each takes, by its schema: any other is a 400, and skiplock is root's
                kind = rest.rsplit("/", 1)[1]
                may("skiplock" not in d, "only root may use this option")
                for k in d:
                    if k not in {"start": ("timeout",), "stop": ("timeout", "keepActive", "overrule-shutdown"),
                                 "shutdown": ("timeout", "forceStop", "keepActive"), "reboot": ("timeout",)}[kind]:
                        raise No(400, f"Parameter verification failed. {k}: property is not defined in schema")
                if kind == "start" and v["status"] == "running":
                    raise No(500, f"VM {x[2]} already running")
                if kind in ("reboot", "shutdown") and v["status"] != "running":
                    raise No(500, f"VM {x[2]} not running")
                if not v.get("locked") and not (v.get("deaf") and kind in ("shutdown", "reboot") and not int(d.get("forceStop", 0))):
                    v["status"] = "running" if kind == "start" or kind == "reboot" and not v.get("stays") else "stopped"
                    v.setdefault("did", []).append(kind)
                return self.task(x[1], "qm" + kind, x[2])
            if how == "PUT" and rest == "/cloudinit":  # its drive made again: VM.Config.Cloudinit
                v.setdefault("did", []).append("cloudinit")
                return None
            if how == "PUT" and rest == "/resize":
                size = int(re.sub(r"\D", "", d["size"]))
                size = size if d["size"].endswith("G") else size >> 30  # the provider gives bytes
                if size < v["disk"]:
                    raise No(500, "shrinking disks is not supported")
                v["disk"] = size
                v["config"]["virtio0"] = re.sub(r"size=\d+G", f"size={size}G", v["config"]["virtio0"])
                return self.task(x[1], "resize", x[2])
            if how == "DELETE" and rest == "/":
                if v["status"] != "stopped":
                    raise No(500, f"unable to destroy VM {x[2]}: VM is running")
                del s["vms"][x[2]]
                return self.task(x[1], "qmdestroy", x[2])
        raise No(403, f"Permission check failed (not one of ctm's: {how} {path})")

    @staticmethod
    def task(node, what, i=""):
        return f"UPID:{node}:0000AAAA:0000BBBB:67000000:{what}:{i}:ctm@pve!ctm:"


if __name__ == "__main__":
    server = ThreadingHTTPServer(("127.0.0.1", 0), H)
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(CERT, KEY)
    server.socket = ctx.wrap_socket(server.socket, server_side=True)
    with open(PORT, "w") as p:
        p.write(str(server.server_port))
    server.serve_forever()
