"""A stand-in for the powerdns resource: its API as the proxy has it (TLS, 401 without a client's token, two zones with
one), and an answer by UDP to whatever is asked.

  fake-powerdns.py <certificate and key> <ports file: https, udp> <the clients' digests, comma-separated> [<https> <udp>]
"""
import hashlib
import json
import os
import socket
import ssl
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

pem, ports, digests = sys.argv[1:4]
https, udp = [int(x) for x in sys.argv[4:]] or [0, 0]


class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def do_GET(self):
        known = hashlib.sha256((self.headers.get("X-API-Key") or "").encode()).hexdigest() in digests.split(",")
        body = json.dumps([{"name": "a.example.com."}, {"name": "b.example.com."}] if known else {}).encode()
        self.send_response(200 if known else 401)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


ThreadingHTTPServer.allow_reuse_address = True
srv = ThreadingHTTPServer(("127.0.0.1", https), H)
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain(pem)
srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
threading.Thread(target=srv.serve_forever, daemon=True).start()
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.bind(("127.0.0.1", udp))
with open(ports + ".new", "w") as f:
    f.write(f"{srv.server_address[1]} {s.getsockname()[1]}\n")
os.replace(ports + ".new", ports)
while True:
    q, who = s.recvfrom(512)
    s.sendto(q[:2] + b"\x80\x05" + q[4:], who)
