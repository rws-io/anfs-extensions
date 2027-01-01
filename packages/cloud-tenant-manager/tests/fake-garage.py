"""A stand-in for Garage's admin API, as cim's proxy shows it to ctm: https, ctm's token, and the calls
that token may make. It keeps no objects: a test writes objects and bytes into the state itself.

  fake-garage.py <state.json> <cert.pem> <key.pem> <port file> <log>
"""
import json
import os
import ssl
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer

STATE, CERT, KEY, PORT, LOG = sys.argv[1:]
TOKEN = "tok1.garagetokensecret"


class No(Exception):
    pass


class Garage(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def do(self):
        raw = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        method, _, arg = self.path.removeprefix("/v2/").partition("?")
        arg, p = arg.partition("=")[2], json.loads(raw) if raw else {}
        with open(LOG, "a") as f:
            f.write(f"{method} {arg} {json.dumps(p)}\n")
        with open(STATE) as f:
            s = json.load(f)
        try:
            if self.headers.get("Authorization") != f"Bearer {TOKEN}":
                raise No(403, "Forbidden: Invalid bearer token")
            if method in s.get("down", []):
                raise No(500, "Internal error")
            status, out = 200, getattr(self, method)(s, arg, p)
        except No as e:
            status, out = e.args[0], {"message": e.args[1]}
        with open(STATE, "w") as f:
            json.dump(s, f)
        body = json.dumps(out).encode()
        self.send_response(status)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    do_GET = do_POST = do

    def bucket(self, s, at):
        b = next((b for b in s["buckets"] if at in (b["id"], b["globalAliases"][0])), None)
        if not b:
            raise No(404, f"Bucket not found: {at}")
        return b

    def CreateBucket(self, s, arg, p):
        if any(p["globalAlias"] in b["globalAliases"] for b in s["buckets"]):
            raise No(409, "Bucket already exists")
        s["next"] += 1
        s["buckets"].append({"id": f"b{s['next']}", "globalAliases": [p["globalAlias"]], "bytes": 0, "objects": 0, "keys": [],
                             "websiteAccess": False, "corsRules": None, "quotas": {"maxSize": None, "maxObjects": None}})
        return s["buckets"][-1]

    def GetBucketInfo(self, s, arg, p):
        return self.bucket(s, arg)

    def UpdateBucket(self, s, arg, p):
        b = self.bucket(s, arg)
        b["quotas"] = p.get("quotas", b["quotas"])
        b["corsRules"] = p["corsRules"] or None if "corsRules" in p else b["corsRules"]
        b["websiteAccess"] = p["websiteAccess"]["enabled"] if "websiteAccess" in p else b["websiteAccess"]
        return b

    def DeleteBucket(self, s, arg, p):
        if self.bucket(s, arg)["objects"]:
            raise No(409, "Tried to delete a non-empty bucket")
        s["buckets"] = [b for b in s["buckets"] if b["id"] != arg]

    def CreateKey(self, s, arg, p):
        s["next"] += 1
        s["keys"].append(f"GK{s['next']}")
        return {"accessKeyId": f"GK{s['next']}", "secretAccessKey": f"garagekeysecret{s['next']}", "name": p["name"]}

    def AllowBucketKey(self, s, arg, p):
        self.bucket(s, p["bucketId"])["keys"].append({"accessKeyId": p["accessKeyId"], "permissions": {"owner": False, **p["permissions"]}})

    def DeleteKey(self, s, arg, p):
        if arg not in s["keys"]:
            raise No(404, f"Access key not found: {arg}")
        s["keys"].remove(arg)
        for b in s["buckets"]:
            b["keys"] = [k for k in b["keys"] if k["accessKeyId"] != arg]


if not os.path.exists(STATE):
    with open(STATE, "w") as f:
        json.dump({"buckets": [], "keys": [], "next": 0}, f)
srv = HTTPServer(("127.0.0.1", 0), Garage)
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain(CERT, KEY)
srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
with open(PORT, "w") as f:
    f.write(str(srv.server_port))
srv.serve_forever()
