"""Whether a DNS server answers at all: asked by UDP for a name that is nobody's, any answer is one.
  asked.py <address> <port>"""
import socket
import sys

q = b"\x12\x34\0\0\0\1\0\0\0\0\0\0\3cim\7invalid\0\0\1\0\1"
with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
    s.settimeout(3)
    s.connect((sys.argv[1], int(sys.argv[2])))
    try:
        s.send(q)
        sys.exit(0 if s.recv(512)[:2] == q[:2] else 1)
    except OSError as e:
        sys.exit(f"{sys.argv[1]} port {sys.argv[2]}: {e}")
