#!/usr/bin/env python3
"""The netboot container's servers, for cim's tests: what is under <data>/config, over HTTP at /cim/
(logged as nginx's combined format does) and over TFTP, each on a free port of 127.0.0.1.

  fake-netboot.py <data> <file that gets "<http> <tftp>">
"""
import http.server
import os
import socket
import struct
import sys
import threading

data, ports = sys.argv[1:]
www, menus = data + "/config/cim/www", data + "/config/menus"


class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = b""
        try:
            with open(www + self.path[len("/cim"):], "rb") as f:
                body, code = f.read(), 200
        except OSError:
            code = 404
        self.send_response(code)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
        os.makedirs(data + "/config/log/nginx", exist_ok=True)
        with open(data + "/config/log/nginx/cim.log", "a") as f:
            f.write('127.0.0.1 - - [x] "GET %s HTTP/1.1" %s %s "-" "-"\n' % (self.path, code, len(body)))

    def log_message(self, *a):
        pass


web = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
threading.Thread(target=web.serve_forever, daemon=True).start()
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.bind(("127.0.0.1", 0))
with open(ports + ".tmp", "w") as f:
    f.write("%s %s\n" % (web.server_port, s.getsockname()[1]))
os.rename(ports + ".tmp", ports)
while True:
    msg, peer = s.recvfrom(1024)
    if struct.unpack(">H", msg[:2])[0] != 1:
        continue
    t = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    t.settimeout(3)
    try:
        with open(os.path.join(menus, msg[2:].split(b"\0")[0].decode()), "rb") as f:
            body = f.read()
    except OSError:
        t.sendto(struct.pack(">HH", 5, 1) + b"file not found\0", peer)
        continue
    try:
        for n in range(len(body) // 512 + 1):
            t.sendto(struct.pack(">HH", 3, n + 1) + body[n * 512:(n + 1) * 512], peer)
            t.recvfrom(64)
    except OSError:
        pass
