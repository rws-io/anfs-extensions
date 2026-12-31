"""The packets' bench's ends of a connection. The standard library only.

  serve <port>...                TCP and UDP: answers with the caller's address; TCP then answers each
                                 thing said, or sends by itself once told "stream"
  ask <address> <port> [udp] [from <address>]     the address it was seen as; refused; nothing
  scan <address> <first> <last>  the TCP ports that answer at all, a refusal too
  flow talk|stream <address> <port> <seconds>     one connection: alive or dead at its end, its answers
                                 and its longest gap
  pull|push <address> <port> <bytes>     so much from it, or to it: all, or stuck when nothing moves for 4 s
  mss <address> <port> [<own>]   the size of a segment to it, and of one from it; <own>: the caller asks
                                 for no larger ones
  watch <port> <seconds> <address>...    asks every address at once over UDP, every 10 ms, each time as
                                 a new caller: a line for each run of rounds with the same ones answering
  vrrp <address> <as> <id>       ten announcements of another master, forged
"""
import concurrent.futures
import socket
import struct
import sys
import threading
import time


def one(c, a):
    try:
        c.sendall((a[0] + "\n").encode())
        while d := c.recv(100):
            while d.startswith(b"stream"):
                c.sendall(b"tick\n")
                time.sleep(0.2)
            if d.startswith(b"pull"):
                c.sendall(b"." * int(d.split()[1]))
                return
            if d.startswith(b"push"):
                n = int(d.split()[1])
                c.sendall(b"go\n")
                while n > 0 and (d := c.recv(65536)):
                    n -= len(d)
            if d.startswith(b"mss"):
                c.sendall(b"%d\n" % c.getsockopt(socket.IPPROTO_TCP, socket.TCP_MAXSEG))
                continue
            c.sendall(b"ok\n")
    except OSError:
        pass


def tcp(port):
    s = socket.socket()
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind(("", port))
    s.listen(50)
    while True:
        threading.Thread(target=one, args=s.accept(), daemon=True).start()


def udp(port):
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.bind(("", port))
    while True:
        _, a = s.recvfrom(100)
        s.sendto(a[0].encode(), a)


def ask(addr, port, *how):
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM if "udp" in how else socket.SOCK_STREAM)
    s.settimeout(1.5)
    try:
        if "from" in how:
            s.bind((how[how.index("from") + 1], 0))
        s.connect((addr, int(port)))
        if "udp" in how:
            s.send(b"x")
        return s.recv(50).decode().strip() or "closed"
    except ConnectionRefusedError:
        return "refused"
    except OSError:
        return "nothing"


def scan(addr, first, last):
    def there(p):
        s = socket.socket()
        s.settimeout(0.7)
        try:
            s.connect((addr, p))
            return p
        except ConnectionRefusedError:
            return p
        except OSError:
            return None
        finally:
            s.close()
    with concurrent.futures.ThreadPoolExecutor(400) as pool:
        return " ".join(str(p) for p in pool.map(there, range(int(first), int(last) + 1)) if p)


def flow(kind, addr, port, secs):
    s = socket.create_connection((addr, int(port)), 3)
    s.settimeout(0.3)
    s.recv(50)
    end = time.time() + float(secs)
    last, gap, n = time.time(), 0, 0
    if kind == "stream":
        s.sendall(b"stream")
    while time.time() < end:
        try:
            if kind == "talk":
                s.sendall(b"x")
                time.sleep(0.2)
            if not s.recv(200):
                break
            now = time.time()
            gap, last, n = max(gap, now - last), now, n + 1
        except TimeoutError:
            pass
        except OSError:
            break
    return f"{'alive' if time.time() - last < 1.5 and time.time() >= end else 'dead'} answers={n} gap={gap:.1f}"


def big(kind, addr, port, size):
    s = socket.create_connection((addr, int(port)), 3)
    s.settimeout(4)
    s.recv(50)
    n, size = 0, int(size)
    try:
        s.sendall(f"{kind} {size}\n".encode())
        if kind == "pull":
            while n < size and (d := s.recv(65536)):
                n += len(d)
        else:
            s.recv(50)
            while n < size:
                n += s.send(b"." * min(65536, size - n))
            n = size if s.recv(50) == b"ok\n" else 0
    except TimeoutError:
        return "stuck"
    return "all" if n == size else f"ended at {n}"


def mss(addr, port, own=None):
    s = socket.socket()
    s.settimeout(3)
    if own:
        s.setsockopt(socket.IPPROTO_TCP, socket.TCP_MAXSEG, int(own))
    s.connect((addr, int(port)))
    s.recv(50)
    s.sendall(b"mss")
    return f"{s.getsockopt(socket.IPPROTO_TCP, socket.TCP_MAXSEG)} {s.recv(50).decode().strip()}"


def watch(port, secs, *addrs):
    rounds, end = [], time.time() + float(secs)
    while time.time() < end:
        socks = {}
        for a in addrs:
            s = socks[a] = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            s.connect((a, int(port)))
        for s in socks.values():
            s.send(b"x")
        rounds.append(socks)
        time.sleep(0.01)
    time.sleep(1)
    runs = []
    for socks in rounds:
        got = []
        for a, s in socks.items():
            s.setblocking(False)
            try:
                s.recv(50)
                got.append(a)
            except OSError:
                pass
            s.close()
        got = "+".join(got) or "none"
        if runs and runs[-1][0] == got:
            runs[-1][1] += 1
        else:
            runs.append([got, 1])
    return "\n".join(f"{g} {n}" for g, n in runs)


def vrrp(addr, who, vrid):
    s = socket.socket(socket.AF_INET, socket.SOCK_RAW, socket.IPPROTO_RAW)
    src, dst = socket.inet_aton(who), socket.inet_aton(addr)
    body = struct.pack("!BBBBBBH", 0x21, int(vrid), 255, 0, 0, 1, 0)
    for _ in range(10):
        s.sendto(struct.pack("!BBHHHBBH4s4s", 0x45, 0, 20 + len(body), 0, 0, 255, 112, 0, src, dst) + body, (addr, 0))
        time.sleep(0.2)
    return "sent"


if __name__ == "__main__":
    cmd, args = sys.argv[1], sys.argv[2:]
    if cmd == "serve":
        for p in map(int, args):
            threading.Thread(target=tcp, args=(p,)).start()
            threading.Thread(target=udp, args=(p,)).start()
    elif cmd in ("pull", "push"):
        print(big(cmd, *args))
    else:
        print({"mss": mss, "ask": ask, "scan": scan, "flow": flow, "watch": watch, "vrrp": vrrp}[cmd](*args))
