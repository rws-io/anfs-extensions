#!/usr/bin/env python3
"""A fake Proxmox API for cim's offer (sh/offer.py): GET alone, over http, on 127.0.0.1. What it
answers is $1, a JSON file read at each request: {<user@realm!token>=<secret>: {<path after
/api2/json>: <data>}}. As Proxmox: a token it does not know is 401, a path that token has not is
403. Its port goes to $2 once it listens. The standard library only.
"""
import http.server
import json
import sys


class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        with open(sys.argv[1]) as f:
            state = json.load(f)
        token = self.headers.get("Authorization", "").removeprefix("PVEAPIToken=")
        path = self.path.removeprefix("/api2/json")
        code = 401 if token not in state else 200 if path in state[token] else 403
        body = json.dumps({"data": state[token][path] if code == 200 else None}).encode()
        self.send_response(code)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *a):
        pass


s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
with open(sys.argv[2], "w") as f:
    f.write(str(s.server_address[1]))
s.serve_forever()
