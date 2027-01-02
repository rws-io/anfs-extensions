"""A stand-in for PowerDNS: its HTTP API as the proxy in front of it lets ctm have it (https, ctm's token, the
zones and nothing else, each site those of its own account), and its answers by UDP, for an A, a TXT and a zone's SOA. The same port also answers, as a
public resolver would, for the names in "public"; every other it does not serve is not there.

  fake-pdns.py <state.json> <cert.pem> <key.pem> <ports file: https, udp> <log>

The state: {"zones": {<name.>: the zone}, "public": [names], "between": [names that have others in them], "lies": every name is there, "away": the proxy has no server, "down": [methods that fail], "lost": [methods that are
done and whose answer is lost], "stale": answers by UDP are of an older serial}.
"""
import json
import os
import re
import socket
import ssl
import struct
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

STATE, CERT, KEY, PORTS, LOG = sys.argv[1:]
TOKENS = {"dnstokensecret": "lab", "dnstokenfar": "far"}   # each site's, as the proxy knows it
LOCK = threading.Lock()


def state():
    with open(STATE) as f:
        return json.load(f)


class No(Exception):
    pass


class Api(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def do(self):
        raw = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        with LOCK:
            with open(LOG, "a") as f:
                f.write(f"{self.command} {self.path} {raw.decode()}\n")
            s = state()
            try:
                self.client = TOKENS.get(self.headers.get("X-API-Key"))
                if not self.client:
                    raise No(401, "")
                m = re.fullmatch(r"/api/v1/servers/localhost/zones(?:/([a-z0-9._-]+\.))?", self.path)
                if not m:
                    raise No(403, "")
                if s.get("away"):
                    raise No(503, "")
                if self.command in s.get("down", []):
                    raise No(500, "Internal Server Error")
                status, out = getattr(self, self.command.lower())(s, m[1], json.loads(raw) if raw else None)
            except No as e:
                status, out = e.args[0], {"error": e.args[1]}
            with open(STATE + ".new", "w") as f:
                json.dump(s, f)
            os.replace(STATE + ".new", STATE)
        if self.command in s.get("lost", []):
            self.connection.close()
            return
        body = b"" if out is None else json.dumps(out).encode()
        self.send_response(status)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    do_GET = do_POST = do_PATCH = do_DELETE = do

    def zone(self, s, name):
        if name not in s["zones"]:
            raise No(404, "Not Found")
        return s["zones"][name]

    def own(self, z):
        """guard.lua's: a client changes the zones of its own account alone."""
        if not z.get("account", "").startswith(self.client + "/"):
            raise No(403, "")

    def get(self, s, name, _):
        if not name:
            return 200, [{k: v for k, v in z.items() if k != "rrsets"} for z in s["zones"].values()]
        return 200, self.zone(s, name)

    def post(self, s, _, p):
        self.own(p)
        if p["name"] in s["zones"]:
            raise No(409, "Conflict")
        z = s["zones"][p["name"]] = {"name": p["name"], "kind": p["kind"], "account": p.get("account", ""), "catalog": p.get("catalog", ""), "serial": 1,
                                     "rrsets": [{"name": p["name"], "type": "SOA", "ttl": 3600, "records": [{"content": "x. y. 1 1 1 1 60"}]}]}
        if p.get("nameservers"):
            z["rrsets"].append({"name": p["name"], "type": "NS", "ttl": 3600, "records": [{"content": n} for n in p["nameservers"]]})
        return 201, z

    def patch(self, s, name, p):
        z = self.zone(s, name)
        self.own(z)
        for x in p["rrsets"]:
            if not ("." + x["name"]).endswith("." + name):
                raise No(422, f"RRset {x['name']} IN {x['type']}: Name is out of zone")
            z["rrsets"] = [y for y in z["rrsets"] if (y["name"], y["type"]) != (x["name"], x["type"])]
            if x["changetype"] == "REPLACE":
                z["rrsets"].append({k: x[k] for k in ("name", "type", "ttl", "records")})
        z["serial"] += 1
        return 204, None

    def delete(self, s, name, _):
        self.own(self.zone(s, name))
        del s["zones"][name]
        return 204, None


def answer(q):
    s, i, labels = state(), 12, []
    while q[i]:
        labels.append(q[i + 1:i + 1 + q[i]].decode())
        i += q[i] + 1
    name, kind, q = ".".join(labels).lower() + ".", struct.unpack(">H", q[i + 1:i + 3])[0], q[:i + 5]

    def say(code, own, data=None):
        rr = b"" if data is None else b"\xc0\x0c" + struct.pack(">2HIH", kind, 1, 60, len(data)) + data
        return q[:2] + struct.pack(">5H", 0x8000 | own << 10 | code, 1, data is not None, 0, 0) + q[12:] + rr

    z = next((z for n, z in s["zones"].items() if ("." + name).endswith("." + n)), None)
    if not z:
        name = name.removesuffix(".")
        # one with data, one on the way to another, and a zone that says "there" of all
        return say(0, 0, b"\xc0\0\x02\x01" if kind == 1 else None) if name in s.get("public", []) else say(0 if s.get("lies") or name in s.get("between", []) else 3, 0)
    if kind == 6:
        return say(0, 1, b"\0\0" + struct.pack(">5I", z["serial"] - bool(s.get("stale")), 1, 1, 1, 60)) if name == z["name"] else say(3, 1)
    found = next((x for x in z["rrsets"] if x["name"] == name and {"A": 1}.get(x["type"]) == kind), None)
    return say(0, 1, socket.inet_aton(found["records"][0]["content"])) if found else say(3, 1)


if not os.path.exists(STATE):
    with open(STATE, "w") as f:
        json.dump({"zones": {}}, f)
udp = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
udp.bind(("127.0.0.1", 0))
srv = ThreadingHTTPServer(("127.0.0.1", 0), Api)
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain(CERT, KEY)
srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
threading.Thread(target=srv.serve_forever, daemon=True).start()
with open(PORTS, "w") as f:
    f.write(f"{srv.server_port} {udp.getsockname()[1]}\n")
while True:
    q, who = udp.recvfrom(4096)
    with LOCK:
        a = answer(q)
    udp.sendto(a, who)
