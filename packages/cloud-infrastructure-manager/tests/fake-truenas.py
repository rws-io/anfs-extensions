"""A fake TrueNAS middleware for the truenas kind's tests: wss://127.0.0.1:<port>/api/current, JSON-RPC
2.0 as TrueNAS 25.04+ speaks it (positional params; a job's call returns its id, core.get_jobs its
end). The standard library only; one client at a time.

  fake-truenas.py <dir>    TLS with <dir>/cert.pem and <dir>/key.pem; writes <dir>/port, then serves
                           until killed. What it holds is <dir>/state.json (made with the defaults
                           below when missing, so a test can edit it between runs); each call is a
                           line in <dir>/calls: "<method> <params as JSON>".

An app of the truenas kind's buckets: is answered for too, while it runs: Garage's admin API and an
S3 that looks at no signature, on the ports and with the certificates its compose config has.
"""
import base64
import hashlib
import json
import os
import socket
import ssl
import struct
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

d = sys.argv[1]
STATE = os.path.join(d, "state.json")
DEFAULT = {
    "user": "truenas_admin", "password": "pw-secret-123", "keys": [], "next_key": 1,
    "interfaces": [
        {"id": "enp0s3", "name": "enp0s3", "type": "PHYSICAL", "ipv4_dhcp": True, "aliases": [],
         "state": {"link_address": "52:54:00:00:00:01", "aliases": [{"type": "INET", "address": "127.0.0.1", "netmask": 8}]}},
        {"id": "enp0s4", "name": "enp0s4", "type": "PHYSICAL", "ipv4_dhcp": False, "aliases": [],
         "state": {"link_address": "52:54:00:00:00:02", "aliases": []}},
    ],
    "pending": False,
    "disks": [{"name": "vda", "serial": ""}, {"name": "vdb", "serial": "tank1"}, {"name": "vdc", "serial": "tank2"}],
    "boot": ["vda"], "sysdataset": "boot-pool", "pools": [], "datasets": [], "shares": [], "next_share": 1,
    "nfs": {"bindip": []}, "service": {"id": 7, "service": "nfs", "enable": False, "state": "STOPPED"},
    "jobs": {}, "next_job": 1,
    "exporters": [], "next_exporter": 1,
    "network": {"ipv4gateway": "", "nameserver1": "", "nameserver2": "", "nameserver3": "",
                "state": {"ipv4gateway": "", "nameserver1": "", "nameserver2": "", "nameserver3": ""}},
    "groups": [{"id": 1, "group": "root", "gid": 0}], "next_group": 41,
    "users": [{"id": 1, "username": "root", "uid": 0, "password_disabled": False,
               "group": {"id": 1, "bsdgrp_gid": 0, "bsdgrp_group": "root"}}], "next_user": 71,
    "perms": {},
    "docker": {"pool": None, "address_pools": [{"base": "172.17.0.0/12", "size": 24}, {"base": "fdd0::/48", "size": 64}]},
    "apps": {}, "snapshottasks": [],
    "garage": {"tokens": [], "buckets": {}, "keys": [], "next": 1},
}
SERVERS = []


class Garage(BaseHTTPRequestHandler):
    """Garage as its proxy shows it: the admin API on one port, the buckets on the other."""

    def log_message(self, *a):
        pass

    def answer(self, status, body=b""):
        body = body if isinstance(body, bytes) else json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Length", "0" if status == 204 else str(len(body)))
        self.end_headers()
        if status != 204:
            self.wfile.write(body)

    def do(self):
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        with LOCK:
            s = load()
            self.admin(s, body) if self.server.admin else self.s3(s, body)
            save(s)

    do_GET = do_POST = do_PUT = do_DELETE = do

    def admin(self, s, body):
        g, path, _, query = s["garage"], *self.path.partition("?")
        if path == "/health":
            return self.answer(200)
        method, arg = path.removeprefix("/v2/"), query.partition("=")[2]
        note(f"garage.{method}", json.loads(body) if body else arg)
        given = (self.headers.get("Authorization") or "").removeprefix("Bearer ")
        token = next((t for t in g["tokens"] if t["secretToken"] == given), None)
        if given != s["apps"]["buckets"]["config"]["services"]["garage"]["environment"]["GARAGE_ADMIN_TOKEN"] \
                and not (token and method in token["scope"]):
            return self.answer(403, {"message": "Forbidden: Invalid bearer token"})
        p, n = json.loads(body) if body else {}, g["next"]
        g["next"] += 1
        if method == "ListAdminTokens":
            return self.answer(200, [{"id": None, "name": "admin_token (from daemon configuration)", "scope": ["*"]}]
                               + [{k: v for k, v in t.items() if k != "secretToken"} for t in g["tokens"]])
        if method == "CreateAdminToken":
            g["tokens"].append({"id": f"tok{n}", "secretToken": f"tok{n}.fakegaragetoken{n}", "name": p["name"], "scope": p["scope"]})
            return self.answer(200, g["tokens"][-1])
        if method == "DeleteAdminToken":
            g["tokens"] = [t for t in g["tokens"] if t["id"] != arg]
        elif method == "ListBuckets":
            return self.answer(200, [{"id": k, "globalAliases": [v["name"]]} for k, v in g["buckets"].items()])
        elif method == "CreateBucket":
            g["buckets"][f"b{n}"] = {"name": p["globalAlias"], "objects": {}}
            return self.answer(200, {"id": f"b{n}"})
        elif method == "DeleteBucket":
            if g["buckets"][arg]["objects"]:
                return self.answer(400, {"message": "Bucket is not empty"})
            del g["buckets"][arg]
        elif method == "CreateKey":
            g["keys"].append(f"GK{n}")
            return self.answer(200, {"accessKeyId": f"GK{n}", "secretAccessKey": f"fakekeysecret{n}"})
        elif method == "DeleteKey":
            g["keys"].remove(arg)
        self.answer(200, {})

    def s3(self, s, body):
        name = (self.headers.get("Host") or "").split(".")[0]
        bucket = next((b for b in s["garage"]["buckets"].values() if b["name"] == name), None)
        signed = any(f"Credential={k}/" in (self.headers.get("Authorization") or "") for k in s["garage"]["keys"])
        if not bucket or not signed and not s["garage"].get("open"):
            return self.answer(404 if self.command == "GET" else 403)
        if self.command == "PUT":
            bucket["objects"][self.path] = base64.b64encode(body).decode()
            return self.answer(200)
        if self.command == "DELETE":
            bucket["objects"].pop(self.path, None)
            return self.answer(204)
        have = bucket["objects"].get(self.path)
        self.answer(200, base64.b64decode(have)) if have else self.answer(404)


def run_app(s, app):
    """The app's two ports, by its config (none: stopped)."""
    while SERVERS:
        srv = SERVERS.pop()
        srv.shutdown()
        srv.server_close()
    if not app or app["state"] != "RUNNING":
        return
    c = app["config"]
    for port, pem in zip(c["services"]["proxy"]["ports"], ("pem", "admin_pem")):
        f = os.path.join(d, f"{pem}.pem")
        with open(f, "w") as out:
            out.write(c["configs"][pem]["content"])
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.load_cert_chain(f)
        srv = ThreadingHTTPServer(("127.0.0.1", int(port.split(":")[1])), Garage)
        srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
        srv.admin = pem == "admin_pem"
        SERVERS.append(srv)
        threading.Thread(target=srv.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True).start()


LOCK = threading.RLock()


def load():
    if not os.path.exists(STATE):
        save(DEFAULT)
    with open(STATE) as f:
        return json.load(f)


def save(s):
    with open(STATE, "w") as f:
        json.dump(s, f, indent=1)


def note(method, params):
    with open(os.path.join(d, "calls"), "a") as f:
        f.write(f"{method} {json.dumps(params)}\n")


def match(rows, filters):
    out = []
    for r in rows:
        ok = True
        for field, op, value in filters or []:
            v = r.get(field)
            if op == "=" and v != value or op == "^" and not str(v or "").startswith(value):
                ok = False
        if ok:
            out.append(r)
    return out


class Err(Exception):
    def __init__(self, msg, code=-32001):
        super().__init__(msg)
        self.code = code


def job(s, result):
    jid = s["next_job"]
    s["next_job"] += 1
    s["jobs"][str(jid)] = {"id": jid, "state": "SUCCESS", "result": result, "error": None}
    return jid


def call(session, method, params):
    s = load()
    p = list(params) + [None] * 4
    if method == "auth.login_ex":
        a = p[0] or {}
        ok = a.get("username") == s["user"] and (
            (a.get("mechanism") == "PASSWORD_PLAIN" and a.get("password") == s["password"])
            or (a.get("mechanism") == "API_KEY_PLAIN" and any(k["key"] == a.get("api_key") for k in s["keys"])))
        session["authed"] = ok
        return {"response_type": "SUCCESS" if ok else "AUTH_ERR"}
    if not session.get("authed"):
        raise Err("Not authenticated")
    r = None
    if method == "system.version":
        r = "TrueNAS-27.0.1"
    elif method == "api_key.query":
        r = [{"id": k["id"], "name": k["name"]} for k in match(s["keys"], p[0])]
    elif method == "api_key.delete":
        s["keys"] = [k for k in s["keys"] if k["id"] != p[0]]
        r = True
    elif method == "api_key.create":
        k = {"id": s["next_key"], "name": p[0]["name"], "username": p[0]["username"], "key": f"{s['next_key']}-fakekey{s['next_key']}"}
        s["next_key"] += 1
        s["keys"].append(k)
        r = dict(k)
    elif method == "interface.query":
        r = s["interfaces"]
    elif method == "interface.has_pending_changes":
        r = s["pending"]
    elif method == "interface.update":
        for i in s["interfaces"]:
            if i["id"] == p[0]:
                i.update(p[1])
                i["configured"] = True
        s["pending"] = True
        r = True
    elif method == "interface.commit":
        # nothing was configured: DHCP stops on a port that is not written down, mgmt too, and is not back
        if s.get("autoconf") and not s["interfaces"][0].get("configured"):
            s["refuse"] = 1000
        elif s.get("cut"):
            s["refuse"] = s["cut"]
        if s.get("refuse"):
            save(s)
            raise ConnectionError
        r = None
    elif method == "interface.checkin":
        s["pending"] = False
        r = None
    elif method == "network.configuration.config":
        r = s["network"]
    elif method == "network.configuration.update":
        s["network"].update(p[0])
        r = s["network"]
    elif method == "disk.query":
        r = s["disks"]
    elif method == "boot.get_disks":
        r = s["boot"]
    elif method == "pool.query":
        r = match(s["pools"], p[0])
    elif method == "pool.create":
        pool = {"id": len(s["pools"]) + 1, "name": p[0]["name"],
                "topology": {"data": [{"type": p[0]["topology"]["data"][0]["type"], "disk": None,
                                       "children": [{"disk": n} for n in p[0]["topology"]["data"][0]["disks"]]}]}}
        s["pools"].append(pool)
        s["datasets"].append({"id": p[0]["name"]})
        r = job(s, pool)
    elif method == "systemdataset.config":
        r = {"id": 1, "pool": s["sysdataset"], "basename": s["sysdataset"] + "/.system"}
    elif method == "systemdataset.update":
        if not any(x["name"] == p[0]["pool"] for x in s["pools"]):
            raise Err("[EINVAL] sysdataset_update.pool: The system dataset cannot be placed on this pool.")
        s["sysdataset"] = p[0]["pool"]
        r = job(s, {"id": 1, "pool": s["sysdataset"]})
    elif method == "core.get_jobs":
        r = [s["jobs"][str(f[2])] for f in p[0] or [] if str(f[2]) in s["jobs"]]
    elif method == "pool.dataset.query":
        r = match(s["datasets"], p[0])
    elif method == "pool.dataset.create":
        if not any(x["name"] == p[0]["name"].split("/")[0] for x in s["pools"]):
            raise Err(f"[ENOENT] pool for {p[0]['name']} does not exist")
        s["datasets"].append({"id": p[0]["name"], **{k: {"parsed": p[0][k]} for k in ("quota", "refquota") if k in p[0]}})
        r = {"id": p[0]["name"]}
    elif method == "pool.dataset.update":
        for x in s["datasets"]:
            if x["id"] == p[0]:
                x.update({k: {"parsed": v} for k, v in p[1].items()})
                r = x
    elif method == "pool.snapshottask.query":
        r = match(s["snapshottasks"], p[0])
    elif method == "pool.snapshottask.create":
        r = dict(p[0], id=len(s["snapshottasks"]) + 1)
        s["snapshottasks"].append(r)
    elif method == "pool.snapshottask.update":
        r = [t for t in s["snapshottasks"] if t["id"] == p[0]][0]
        r.update(p[1])
    elif method == "docker.config":
        r = s["docker"]
    elif method == "docker.status":
        r = {"status": "RUNNING", "description": ""} if s["docker"]["pool"] else {"status": "UNCONFIGURED", "description": "No pool set"}
    elif method == "docker.update":
        s["docker"].update(p[0])
        r = job(s, s["docker"])
    elif method == "app.query":
        r = match([{k: v for k, v in a.items() if k != "config"} for a in s["apps"].values()], p[0])
    elif method == "app.config":
        r = s["apps"][p[0]]["config"]
    elif method in ("app.create", "app.update", "app.start"):
        name = p[0]["app_name"] if method == "app.create" else p[0]
        if method == "app.create" and not s["docker"]["pool"]:
            raise Err("[EFAULT] No pool configured for Docker")
        a = s["apps"].setdefault(name, {"name": name, "custom_app": True})
        a["state"] = "RUNNING"
        conf = p[0] if method == "app.create" else p[1] or {}
        if "custom_compose_config" in conf:
            a["config"] = conf["custom_compose_config"]
        run_app(s, a)
        r = job(s, True)
    elif method == "sharing.nfs.query":
        r = match(s["shares"], p[0])
    elif method == "sharing.nfs.create":
        if p[0].get("mapall_user") and p[0].get("maproot_user"):
            raise Err("[EINVAL] sharing_nfs_create.mapall_user: maproot and mapall are mutually exclusive")
        if p[0].get("mapall_user") and not any(u["username"] == p[0]["mapall_user"] for u in s["users"]):
            raise Err(f"[EINVAL] sharing_nfs_create.mapall_user: user {p[0]['mapall_user']} does not exist")
        sh = dict(p[0], id=s["next_share"])
        s["next_share"] += 1
        s["shares"].append(sh)
        r = sh
    elif method == "sharing.nfs.update":
        for sh in s["shares"]:
            if sh["id"] == p[0]:
                sh.update(p[1])
                r = sh
    elif method == "group.query":
        r = match(s["groups"], p[0])
    elif method == "group.create":
        if any(g["group"] == p[0]["name"] or g["gid"] == p[0]["gid"] for g in s["groups"]):
            raise Err(f"[EEXIST] group {p[0]['name']} or gid {p[0]['gid']} exists")
        g = {"id": s["next_group"], "group": p[0]["name"], "gid": p[0]["gid"]}
        s["next_group"] += 1
        s["groups"].append(g)
        r = g["id"]
    elif method == "user.query":
        r = match(s["users"], p[0])
    elif method == "user.create":
        a = p[0]
        if ":" in a.get("full_name", ""):   # as 27.0.1 does: the name goes into passwd
            raise Err("[EINVAL] user_create.full_name: The ':' character is not allowed.")
        grp = [g for g in s["groups"] if g["id"] == a.get("group")]
        if not grp:
            raise Err(f"[ENOENT] group id {a.get('group')} does not exist")
        u = {"id": s["next_user"], "username": a["username"], "uid": a["uid"], "password_disabled": a.get("password_disabled", False),
             "shell": a.get("shell"), "home": a.get("home"),
             "group": {"id": grp[0]["id"], "bsdgrp_gid": grp[0]["gid"], "bsdgrp_group": grp[0]["group"]}}
        s["next_user"] += 1
        s["users"].append(u)
        r = u["id"]
    elif method == "user.update":
        for u in s["users"]:
            if u["id"] == p[0]:
                if "group" in p[1]:
                    g = [g for g in s["groups"] if g["id"] == p[1]["group"]][0]
                    u["group"] = {"id": g["id"], "bsdgrp_gid": g["gid"], "bsdgrp_group": g["group"]}
                if "password_disabled" in p[1]:
                    u["password_disabled"] = p[1]["password_disabled"]
        r = p[0]
    elif method == "filesystem.stat":
        if not any("/mnt/" + x["id"] == p[0] for x in s["datasets"]):
            raise Err(f"[ENOENT] {p[0]}: no such file or directory")
        r = dict(s["perms"].get(p[0]) or {"uid": 0, "gid": 0, "mode": 0o40755})
    elif method == "filesystem.setperm":
        s["perms"][p[0]["path"]] = {"uid": p[0]["uid"], "gid": p[0]["gid"], "mode": 0o40000 | int(p[0]["mode"], 8)}
        r = job(s, None)
    elif method == "reporting.exporters.query":
        if "exporters" not in s:
            raise Err("Method does not exist", -32601)
        r = match(s["exporters"], p[0] if p else [])
    elif method == "reporting.exporters.create":
        e = dict(p[0], id=s["next_exporter"])
        s["next_exporter"] += 1
        s["exporters"].append(e)
        r = e
    elif method == "reporting.exporters.update":
        for e in s["exporters"]:
            if e["id"] == p[0]:
                e.update(p[1])
                r = e
    elif method == "nfs.config":
        r = s["nfs"]
    elif method == "nfs.update":
        s["nfs"].update(p[0])
        r = s["nfs"]
    elif method == "service.query":
        r = match([s["service"]], p[0])
    elif method == "service.update":
        s["service"].update(p[1])
        r = s["service"]["id"]
    elif method == "service.start" and s.get("v25_04"):
        if p[1] != {"silent": False}:
            raise Err("a start that fails would be silent")
        s["service"]["state"] = "RUNNING"
        r = True
    elif method == "service.control" and not s.get("v25_04"):
        if p[0] == "START":
            s["service"]["state"] = "RUNNING"
        r = job(s, True)
    else:
        raise Err("Method does not exist", -32601)
    save(s)
    return r


def recv_exact(c, n, buf):
    while len(buf[0]) < n:
        data = c.recv(65536)
        if not data:
            raise ConnectionError
        buf[0] += data
    out, buf[0] = buf[0][:n], buf[0][n:]
    return out


def send(c, obj):
    data = json.dumps(obj).encode()
    n = len(data)
    head = bytes([0x81]) + (bytes([n]) if n < 126 else bytes([126]) + struct.pack("!H", n) if n < 65536
                            else bytes([127]) + struct.pack("!Q", n))
    c.sendall(head + data)


def serve(c):
    buf = [b""]
    while b"\r\n\r\n" not in buf[0]:
        data = c.recv(65536)
        if not data:
            return
        buf[0] += data
    head, buf[0] = buf[0].split(b"\r\n\r\n", 1)
    if not head.split(b"\r\n", 1)[0].startswith(b"GET /api/current "):
        c.sendall(b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n")
        return
    key = [l.split(b":", 1)[1].strip() for l in head.split(b"\r\n") if l.lower().startswith(b"sec-websocket-key:")][0]
    accept = base64.b64encode(hashlib.sha1(key + b"258EAFA5-E914-47DA-95CA-C5AB0DC85B11").digest())
    c.sendall(b"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
              b"Sec-WebSocket-Accept: " + accept + b"\r\n\r\n")
    session = {}
    while True:
        b0, b1 = recv_exact(c, 2, buf)
        n = b1 & 0x7F
        if n == 126:
            n = struct.unpack("!H", recv_exact(c, 2, buf))[0]
        elif n == 127:
            n = struct.unpack("!Q", recv_exact(c, 8, buf))[0]
        mask = recv_exact(c, 4, buf) if b1 & 0x80 else b"\0\0\0\0"
        data = bytes(b ^ mask[i % 4] for i, b in enumerate(recv_exact(c, n, buf)))
        if b0 & 0x0F == 0x8:
            return
        msg = json.loads(data)
        note(msg["method"], msg.get("params"))
        try:
            with LOCK:
                r = call(session, msg["method"], msg.get("params") or [])
            send(c, {"jsonrpc": "2.0", "id": msg["id"], "result": r})
        except Err as e:
            # a method it does not have: no data, as the real one (api/base/server/ws_handler/rpc.py, 25.04 and 27.0)
            err = {"code": e.code, "message": str(e)}
            if e.code != -32601:
                err["data"] = {"errname": "EFAULT", "reason": str(e)}
            send(c, {"jsonrpc": "2.0", "id": msg["id"], "error": err})


def main():
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(os.path.join(d, "cert.pem"), os.path.join(d, "key.pem"))
    srv = socket.socket()
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", 0))
    srv.listen(4)
    with open(os.path.join(d, "port.tmp"), "w") as f:
        f.write(str(srv.getsockname()[1]))
    os.replace(os.path.join(d, "port.tmp"), os.path.join(d, "port"))
    while True:
        raw, _ = srv.accept()
        s = load()
        if s.get("refuse"):  # its network changes: no answer, so many times
            s["refuse"] -= 1
            save(s)
            raw.close()
            continue
        try:
            c = ctx.wrap_socket(raw, server_side=True)
        except (ssl.SSLError, OSError):
            raw.close()
            continue
        try:
            serve(c)
        except (ConnectionError, OSError, ValueError):
            pass
        finally:
            c.close()


if __name__ == "__main__":
    main()
