"""One guest's serial console, by Proxmox's websocket and ctm's own token. The standard library only.

  terminal.py person 3< request.json    on this terminal, raw; Ctrl-] leaves
  terminal.py answers 3< request.json   until the guest asks for a login there, <wait> seconds at most:
                                        one line, yes; no <why>; or unseen <why>: it cannot be looked at
  terminal.py lines 3< request.json     for the door: a JSON object a line, bytes in base64
    stdin   {"in": "<base64>"} typed, {"size": [<cols>, <rows>]}; its end closes the terminal
    stdout  {"open": true}, then {"out": "<base64>"} shown, and last {"end": "<why, in words>"}

The request (ctm): {endpoint, insecure, token_file, pool, vmid, cols, rows, held}, on descriptor 3. The
token and Proxmox's ticket are in no argument, output or error; what is typed and shown is kept
nowhere.

The last line on stderr says how it went: "end <why>", exit 0; or, exit 1, that it was never open,
"<code> <why>": pending (not in the pool), stopped (it does not run), right (the token has no
VM.Console), refused (Proxmox would not). Exit 2: the cluster could not be asked.

How Proxmox does it (9: PVE/API2/Qemu.pm, pve-http-server, termproxy): POST .../termproxy starts a
listener on the node that is asked, for ten seconds, whichever node the guest is on, and answers a
port and a ticket. GET .../vncwebsocket on that same node joins the websocket to the port. The first
message is <user>:<ticket> and a line's end, the answer OK. Then ours are 0:<bytes>:<data> typed,
1:<cols>:<rows>: the size, 2 to be kept open; what comes is what is shown, as it is.

The guest's serial line has one caller at a time: Proxmox opens a second terminal, and it shows nothing
until the first has gone. So the one here before is told to go (Held): its process, by a signal.
"""
import base64
import binascii
import fcntl
import hashlib
import http.client
import json
import os
import re
import select
import signal
import socket
import ssl
import struct
import sys
import time
import urllib.parse

# -I leaves the script's own directory out
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from pve import Api, No, pool, words  # noqa: E402

WAIT = 20       # seconds for an answer of Proxmox's
PING = 30       # seconds between two signs of life
IDLE = float(os.environ.get("_CTM_TERMINAL_IDLE") or 15 * 60)  # seconds with nothing typed (lines)
PIECE = 4096    # bytes of what is typed in one message: Proxmox's buffers are small
GOES = 5        # seconds that the one before has to go, before it is stopped
LINE = 64 * 1024
MOST = 1 << 20  # bytes in one frame of Proxmox's


class Shut(Exception):
    """It was not opened: (code, why)."""


class End(Exception):
    """It is over: why."""


class Lost(End):
    """The connection to Proxmox is gone."""


def dial(api, at=None):
    """A TLS connection to the API's host, or to the address one before had of it: a name may be
    several nodes', and the terminal is on the one that was asked."""
    u = urllib.parse.urlsplit(api.base)
    s = None
    try:
        s = socket.create_connection((at or u.hostname, u.port or 443), timeout=WAIT)
        s.setsockopt(socket.SOL_SOCKET, socket.SO_KEEPALIVE, 1)
        s.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        node = s.getpeername()[0]
        return api.ctx.wrap_socket(s, server_hostname=u.hostname), node
    except OSError as e:
        if s is not None:
            s.close()
        raise No(f"{api.base} does not answer ({e.strerror or type(e).__name__})") from None


def ask(api, path):
    """Proxmox's terminal on the guest's serial port, started: its answer, and the node's address."""
    u = urllib.parse.urlsplit(api.base)
    s, node = dial(api)
    c = http.client.HTTPSConnection(u.hostname, u.port, context=api.ctx)
    c.sock = s
    try:
        c.request("POST", f"{u.path}{path}/termproxy", "serial=serial0",
                  {"Authorization": f"PVEAPIToken={api.token}", "Content-Type": "application/x-www-form-urlencoded"})
        a = c.getresponse()
        body = a.read()
        if a.status == 403:
            raise Shut("right", words(a.reason))
        if a.status != 200:
            raise Shut("refused", f"termproxy: {a.status} {words(a.reason)}")
        d = json.loads(body)["data"]
        return {"user": str(d["user"]), "ticket": str(d["ticket"]), "port": int(d["port"])}, node
    except (OSError, http.client.HTTPException, ValueError, KeyError, TypeError) as e:
        # not its words: a body of Proxmox's that does not read may have the ticket in it
        raise No(f"{api.base} gave no terminal ({type(e).__name__})") from None
    finally:
        c.close()


class Ws:
    """The websocket, as much of RFC 6455 as Proxmox speaks."""

    def __init__(self, api, node, path, ticket):
        u = urllib.parse.urlsplit(api.base)
        self.sock, _ = dial(api, node)
        self.raw, self.part, self.data = b"", b"", b""
        key = base64.b64encode(os.urandom(16)).decode()
        q = urllib.parse.urlencode({"port": ticket["port"], "vncticket": ticket["ticket"]})
        try:
            self.sock.sendall((f"GET {u.path}{path}/vncwebsocket?{q} HTTP/1.1\r\nHost: {u.netloc}\r\n"
                               f"Authorization: PVEAPIToken={api.token}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                               f"Sec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Protocol: binary\r\n\r\n").encode())
            while b"\r\n\r\n" not in self.raw:
                more = self.sock.recv(4096)
                if not more or len(self.raw) > LINE:
                    raise Shut("refused", "the websocket: it was closed")
                self.raw += more
        except OSError as e:
            raise No(f"the terminal's websocket does not answer ({type(e).__name__})") from None
        head, self.raw = self.raw.split(b"\r\n\r\n", 1)
        first, *rest = head.decode("latin-1").split("\r\n")
        status = first.split(" ")[1] if " " in first else "?"
        if status != "101":
            raise Shut("right" if status == "403" else "refused", f"vncwebsocket: {words(status)}")
        fields = {k.strip().lower(): v.strip() for k, _, v in (h.partition(":") for h in rest)}
        proof = base64.b64encode(hashlib.sha1(key.encode() + b"258EAFA5-E914-47DA-95CA-C5AB0DC85B11").digest()).decode()
        if fields.get("sec-websocket-accept") != proof:
            raise Shut("refused", "vncwebsocket: its answer is not a websocket's")

    def send(self, data, kind=2):
        mask = os.urandom(4)
        n = len(data)
        size = struct.pack("!B", 128 | n) if n < 126 else struct.pack("!BH", 128 | 126, n)
        masked = (int.from_bytes(data, "big") ^ int.from_bytes((mask * (n // 4 + 1))[:n], "big")).to_bytes(n, "big")
        self.sock.settimeout(WAIT)
        try:
            self.sock.sendall(bytes([128 | kind]) + size + mask + masked)
        except OSError:
            raise Lost("the connection to Proxmox was lost") from None

    def read(self):
        """What has come, without waiting: whole messages' bytes, maybe none."""
        self.sock.settimeout(0)
        try:
            # one read, then all that TLS holds already: select does not see that
            more = self.sock.recv(65536)
            if not more:
                raise Lost("Proxmox closed the terminal")
            self.raw += more
            while self.sock.pending():
                self.raw += self.sock.recv(65536)
        except (ssl.SSLWantReadError, ssl.SSLWantWriteError, BlockingIOError):
            pass
        except OSError:
            raise Lost("the connection to Proxmox was lost") from None
        return self.messages()

    def messages(self):
        out = b""
        while (f := self.frame()) is not None:
            last, kind, data = f
            if kind == 8:
                # what came before it is shown first
                self.closed = True
                break
            if kind == 9:
                self.send(data[:125], 10)
            elif kind in (0, 1, 2):
                self.part += data
                if len(self.part) > MOST:
                    raise Lost("Proxmox sent too much at once")
                if last:
                    out, self.part = out + self.part, b""
        return out

    closed = False

    def frame(self):
        b = self.raw
        if len(b) < 2:
            return None
        n, at = b[1] & 127, 2
        if n == 126:
            n, at = int.from_bytes(b[2:4], "big"), 4
        elif n == 127:
            n, at = int.from_bytes(b[2:10], "big"), 10
        if len(b) >= at and (n > MOST or b[1] & 128):
            raise Lost("Proxmox sent what is no terminal's")
        if len(b) < at + n:
            return None
        self.raw = b[at + n:]
        return b[0] & 128, b[0] & 15, b[at:at + n]

    def login(self, user, ticket):
        self.send(f"{user}:{ticket}\n".encode())
        end, got = time.monotonic() + WAIT, self.messages()
        while len(got) < 2 and not self.closed and time.monotonic() < end:
            select.select([self.sock], [], [], 1)
            got += self.read()
        if got[:2] != b"OK":
            raise Shut("refused", "Proxmox's terminal did not take its own ticket")
        self.data = got[2:]


class Held:
    """The guest's console is this process's: a lock on a file that says whose. taken: readable once
    another wants it."""

    def __init__(self, path):
        self.taken, w = os.pipe()
        os.set_blocking(w, False)

        def told(*_):
            try:
                os.write(w, b"x")
            except BlockingIOError:
                pass
        signal.signal(signal.SIGUSR1, told)
        self.file = open(path, "a+", opener=lambda p, flags: os.open(p, flags, 0o600))
        began = time.monotonic()
        told_to = None
        while True:
            try:
                fcntl.flock(self.file, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                pass
            past = time.monotonic() - began
            if past > WAIT:
                raise Shut("refused", "the console opened before this one does not go")
            pid = self.whose()
            if pid and (pid != told_to or past > GOES):
                try:
                    os.kill(pid, signal.SIGKILL if past > GOES else signal.SIGUSR1)
                except OSError:
                    pass
                told_to = pid
            time.sleep(0.1)
        self.file.truncate(0)
        self.file.write(str(os.getpid()))
        self.file.flush()

    def whose(self):
        """The process that has it, when it is one of these."""
        self.file.seek(0)
        pid = self.file.read(20)
        try:
            with open(f"/proc/{int(pid)}/cmdline", "rb") as f:
                return int(pid) if b"/terminal.py\0" in f.read() else None
        except (OSError, ValueError):
            return None


class Person:
    """This terminal, raw until it is over."""
    idle = None

    def __init__(self):
        import termios
        import tty
        self.was, self.termios = termios.tcgetattr(0), termios
        self.size = True
        self.wake, w = os.pipe()
        os.set_blocking(self.wake, False)
        os.set_blocking(w, False)
        signal.set_wakeup_fd(w, warn_on_full_buffer=False)
        signal.signal(signal.SIGWINCH, lambda *_: setattr(self, "size", True))
        for s in (signal.SIGTERM, signal.SIGHUP):
            signal.signal(s, lambda *_: sys.exit(1))
        self.fds = [0, self.wake]
        self.say("The serial console. Ctrl-] leaves; Enter asks for its login.\r\n")
        tty.setraw(0)

    def read(self, ready):
        if self.wake in ready:
            os.read(self.wake, 512)
        if self.size:
            self.size = False
            cols, rows = os.get_terminal_size(0)
            yield "size", (cols or 80, rows or 24)
        if 0 in ready:
            typed = os.read(0, 65536)
            yield "in", typed.split(b"\x1d")[0]
            if not typed or b"\x1d" in typed:
                raise End("left")

    def show(self, data):
        while data:
            data = data[os.write(1, data):]

    def say(self, text):
        self.show(text.encode())

    def over(self, why):
        self.termios.tcsetattr(0, self.termios.TCSADRAIN, self.was)
        self.say(f"\r\nThe console is closed: {why}.\r\n")


class Lines:
    """The door: a JSON object a line, each way."""
    idle = IDLE

    def __init__(self):
        self.fds, self.raw = [0], b""
        self.put({"open": True})

    @staticmethod
    def put(what):
        sys.stdout.write(json.dumps(what) + "\n")
        sys.stdout.flush()

    def read(self, ready):
        if 0 not in ready:
            return
        more = os.read(0, 65536)
        if not more:
            raise End("its caller closed it")
        *lines, self.raw = (self.raw + more).split(b"\n")
        for line in lines:
            if line.strip():
                yield self.said(line)
        if len(self.raw) > LINE:
            raise End("a line is too long")

    @staticmethod
    def said(line):
        try:
            d = json.loads(line)
            (k, v), = d.items()
            if k == "in":
                return k, base64.b64decode(v, validate=True)
            if k == "size" and [type(n) for n in v] == [int, int] and all(0 < n < 1000 for n in v):
                return k, tuple(v)
        except (ValueError, TypeError, AttributeError, RecursionError, binascii.Error):
            pass
        raise End("a line that is not a terminal's")

    def show(self, data):
        for at in range(0, len(data), 32768):
            self.put({"out": base64.b64encode(data[at:at + 32768]).decode()})

    def over(self, why):
        self.put({"end": why})


def run(ws, side, held):
    """Both ways, until one side ends it."""
    typed = time.monotonic()
    ping = typed + PING
    if ws.data:
        side.show(ws.data)
    while True:
        if ws.closed:
            raise End("Proxmox closed the terminal")
        now = time.monotonic()
        if side.idle and now - typed >= side.idle:
            raise End(f"nothing was typed for {side.idle / 60:g} minutes")
        if now >= ping:
            ws.send(b"2")
            ping = now + PING
        until = min(ping, typed + side.idle if side.idle else ping) - now
        ready, _, _ = select.select([ws.sock, held.taken, *side.fds], [], [], max(until, 0))
        if held.taken in ready:
            raise End("it was opened somewhere else")
        for kind, v in side.read(ready):
            if kind == "size":
                ws.send(b"1:%d:%d:" % v)
                continue
            typed = time.monotonic()
            for at in range(0, len(v), PIECE):
                piece = v[at:at + PIECE]
                ws.send(b"0:%d:%s" % (len(piece), piece))
        if ws.sock in ready:
            side.show(ws.read())


LOGIN = re.compile(rb"login: ?$")


def answers(r):
    """Whether the guest has started up. The images have no guest agent, and no way leads from the site's host
    to a tenant's network, so its login prompt is what ctm's rights show of it: systemd gives one once
    cloud-init has put the keys in and users may log in, when ssh is started too. Nothing is typed but
    Enter, for a prompt that was there before, and only where nothing is being shown."""
    end, why = time.monotonic() + r["wait"], "no login is asked for yet"
    while (left := end - time.monotonic()) > 0:
        try:
            ws, held = opened(Api(r, max(1, min(WAIT, left))), r)
            try:
                if wakes(ws, held, end):
                    return "yes"
                return f"no {why}"
            finally:
                ws.sock.close()
                held.file.close()
        except Shut as e:
            if e.args[0] in ("right", "pending"):
                return f"unseen {e.args[1]}"
            why = e.args[1]
        except Lost:
            pass
        except End as e:
            return f"unseen {e}"
        except No as e:
            why = str(e)
        time.sleep(max(0, min(2, end - time.monotonic())))
    return f"no {why}"


def wakes(ws, held, end):
    seen, quiet = ws.data, time.monotonic()
    while not LOGIN.search(re.sub(rb"\x1b\[[0-9;?]*[A-Za-z]", b"", seen)):
        now = time.monotonic()
        if ws.closed:
            raise Lost("Proxmox closed the terminal")
        if now >= end:
            return False
        if now - quiet >= 3:
            ws.send(b"0:1:\r")
            quiet = now
        ready, _, _ = select.select([ws.sock, held.taken], [], [], max(0, min(1, end - now)))
        if held.taken in ready:
            raise End("its console was opened by somebody")
        if ws.sock in ready:
            if more := ws.read():
                seen, quiet = (seen + more)[-512:], time.monotonic()
    return True


def opened(api, r):
    """The guest's terminal, open and logged in to: (the websocket, the hold on it)."""
    v = next((v for v in pool(api, r["pool"]) or [] if v["vmid"] == r["vmid"] and v["type"] == "qemu"), None)
    if v is None:
        raise Shut("pending", f"VM {r['vmid']} is not in {r['pool']}")
    if v.get("status") != "running":
        raise Shut("stopped", f"its status is {words(v.get('status'))}")
    if not re.fullmatch(r"[A-Za-z0-9-]+", str(v["node"])):
        raise Shut("refused", "its node has no name")
    path = f"/nodes/{v['node']}/qemu/{r['vmid']}"
    held = Held(r["held"])
    try:
        ticket, node = ask(api, path)
        ws = Ws(api, node, path, ticket)
    except (Shut, No):
        held.file.close()
        raise
    try:
        ws.login(ticket["user"], ticket["ticket"])
    except End as e:
        ws.sock.close()
        held.file.close()
        raise Shut("refused", str(e)) from None
    return ws, held


def main(how, r):
    ws, held = opened(Api(r, WAIT), r)
    side = Person() if how == "person" else Lines()
    why = "it was stopped"
    try:
        if how == "lines":
            ws.send(b"1:%d:%d:" % (r["cols"], r["rows"]))
        run(ws, side, held)
    except End as e:
        why = str(e)
    except OSError:
        # the side it is for is gone
        why = "its caller is gone"
    finally:
        try:
            side.over(why)
        except OSError:
            pass
        ws.sock.close()
        print(f"end {why}", file=sys.stderr)


if __name__ == "__main__":
    try:
        with os.fdopen(3) as f:
            asked = json.load(f)
        if sys.argv[1] == "answers":
            print(answers(asked))
            sys.exit()
        main(sys.argv[1], asked)
    except Shut as e:
        print(*e.args, file=sys.stderr)
        sys.exit(1)
    except No as e:
        print(e, file=sys.stderr)
        sys.exit(2)
    # what was said is flushed; a reader that has gone is not to be told of
    os._exit(0)
