"""ctm's door: a socket of the user's own on which a program asks ctm, and nothing else, over
anfs rpc. The standard library only.

  door.py open <socket> <ctm>   serve it, until stopped
  door.py ask <socket>    whether a door answers there: exit 0 when it does
  door.py methods         the methods it takes, a line each
  door.py join [<socket>] one connection to it on stdin and stdout: what an ssh key may be limited to, by its line in
                          authorized_keys (ctm help door). So it needs no PATH, no anfs and nothing of a login, looks
                          at nothing that its caller says, and finds the socket where ctm door up puts it

The protocol is anfs rpc's: JSON-RPC 2.0, a request a line. Only a method in ALLOWED is passed on,
each to an `anfs rpc` of its own under the grant the method needs, so calls run side by side and
one that goes on is not in another's way. What is passed on is written here again from what was
read (one method, params that are plain values), never the caller's bytes. Which params a method
takes is ctm's declaration, and anfs rpc refuses any other.

An instance's console is no call: ctm.instance.attach takes its connection over (Caller.terminal),
to a ctm of its own whose lines are the console's (sh/terminal.py). That one ends with its caller.

A call runs to its end whether or not its caller is still there: what it says is read all the same.
Who may call is the socket's permissions: its user alone (0600, in a directory 0700).
"""
import json
import os
import re
import shutil
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import threading

# method: the grant it runs under, and how long a call that does not stream may take, in seconds
ALLOWED = {
    "ctm.tenant.list": ("read", 60),
    "ctm.tenant.show": ("read", 60),
    "ctm.tenant.create": ("write", 60),
    "ctm.tenant.update": ("write", 60),
    "ctm.tenant.plan": ("write", 900),
    "ctm.tenant.apply": ("write", 7200),
    "ctm.tenant.test": ("write", 300),
    "ctm.instance.list": ("read", 60),
    "ctm.instance.show": ("read", 60),
    "ctm.instance.create": ("write", 60),
    # those that ask cim wait up to a minute for another cim, then for the routers
    "ctm.instance.update": ("write", 240),
    "ctm.instance.remove": ("write", 60),
    # a guest has 90 seconds to shut down, Proxmox some more to say so, and one that starts 120 to answer
    "ctm.instance.down": ("write", 540),
    "ctm.instance.up": ("write", 540),
    "ctm.instance.restart": ("write", 540),
    "ctm.image.list": ("read", 60),
    "ctm.image.show": ("read", 60),
    # the guest's 90 seconds, then cleaning and writing its disk
    "ctm.image.create": ("write", 5400),
    "ctm.image.remove": ("write", 240),
    "ctm.public_address.list": ("read", 60),
    "ctm.public_address.create": ("write", 240),
    "ctm.public_address.connect": ("write", 240),
    "ctm.public_address.disconnect": ("write", 240),
    "ctm.public_address.remove": ("write", 240),
    "ctm.public_address_pool.list": ("read", 60),
    "ctm.security_group.list": ("read", 60),
    "ctm.security_group.create": ("write", 240),
    "ctm.security_group.update": ("write", 240),
    "ctm.security_group.remove": ("write", 60),
    "ctm.storage_pool.list": ("read", 60),
    "ctm.bucket.list": ("read", 120),
    "ctm.bucket.show": ("read", 120),
    "ctm.bucket.create": ("write", 240),
    "ctm.bucket.update": ("write", 240),
    # with all that is in it
    "ctm.bucket.remove": ("write", 3600),
    "ctm.bucket_key.list": ("read", 60),
    "ctm.bucket_key.create": ("write", 240),
    "ctm.bucket_key.remove": ("write", 240),
    "ctm.dns_zone.list": ("read", 60),
    "ctm.dns_zone.show": ("read", 60),
    "ctm.dns_zone.create": ("write", 120),
    "ctm.dns_zone.remove": ("write", 120),
    "ctm.dns_record.list": ("read", 60),
    "ctm.dns_record.show": ("read", 60),
    "ctm.dns_record.create": ("write", 120),
    "ctm.dns_record.update": ("write", 120),
    "ctm.dns_record.remove": ("write", 120),
}
# what a method takes on the command line and not here: a file of this host's to read
KEPT = {"ctm.tenant.create": {"ssh_key"}}
# how a public key starts, and a password's hash. ctm checks the whole of each; anything else is
# stopped here, before anfs logs the command it is an argument of: it may be the private one, or
# the password
HASH = re.compile(r"\$6\$[./A-Za-z0-9=$]+")
KEY = re.compile(r"(ssh-(ed25519|rsa)|ecdsa-sha2-[^ ]+|sk-[^ ]+) ")
# what an SDK asks of any anfs before its first call; both say only what concerns ctm
ABOUT = ("rpc.discover", "anfs.version.show")
# a stream, not a call. Its params, each with its type and whether it has to be there
TERMINAL = "ctm.instance.attach"
TAKES = {"tenant": (str, True), "name": (str, True), "site": (str, False), "cols": (int, False), "rows": (int, False)}
TERMINALS = threading.BoundedSemaphore(8)
LINE = 64 * 1024
CALLS = threading.BoundedSemaphore(16)
SEND = 30  # seconds a caller may leave its answer unread


class No(Exception):
    def __init__(self, code, why, at=None, field=None):
        """field: (its name, a word for what is wrong with it), where one is at fault: as anfs 0.52.0 says
        a tool's (the message JSON), and as those after it do (the error's data)."""
        super().__init__(json.dumps({"error": why, "field": field[0], "code": field[1]}) if field else why)
        self.code, self.at, self.data = code, at, {"field": field[0], "code": field[1]} if field else None


def once(pairs):
    out = dict(pairs)
    if len(out) != len(pairs):
        raise ValueError("a key given twice")
    return out


def bad(v):
    raise ValueError(f"{v} is not JSON")


def plain(v):
    return v is None or isinstance(v, (int, float)) or isinstance(v, str) and not re.search(r"[\x00-\x1f\x7f\ud800-\udfff]", v)


def taken(method):
    """Whether it is a method on this door."""
    return isinstance(method, str) and (method in ALLOWED or method in ABOUT or method == TERMINAL)


def request(line):
    """A line as (id, method, params), or None for one that asks no answer (no id: never run)."""
    try:
        r = json.loads(line, object_pairs_hook=once, parse_constant=bad)
    except (ValueError, RecursionError) as e:
        raise No(-32700, f"not JSON: {e}") from None
    if not isinstance(r, dict):
        raise No(-32600, "a request is one object a line")
    if "id" not in r and "method" in r:
        return None
    at = r.get("id")
    if not isinstance(at, (int, str)) or isinstance(at, bool):
        raise No(-32600, "id is a string or a whole number")
    if r.get("jsonrpc") != "2.0" or set(r) - {"jsonrpc", "id", "method", "params"}:
        raise No(-32600, "a request is jsonrpc 2.0, id, method and params", at)
    method, params = r.get("method"), {} if r.get("params") is None else r["params"]
    if not taken(method):
        raise No(-32002, f"refused: {json.dumps(method)} is not on ctm's door", at)
    if not isinstance(params, dict):
        raise No(-32602, "params is an object, by name", at)
    if method in ABOUT and params:
        if method != "rpc.discover" or set(params) != {"method"}:
            raise No(-32602, f"{method} takes {'method and no other param' if method == 'rpc.discover' else 'no params'}", at)
        # one method of the door's: a client asks which of its params are secret
        if not taken(params["method"]):
            raise No(-32002, f"refused: {json.dumps(params['method'])} is not on ctm's door", at)
    for k in KEPT.get(method, set()) & set(params):
        raise No(-32602, f"param {json.dumps(k)} is a file of this host's: not on ctm's door", at)
    for k, v in params.items():
        if not re.fullmatch(r"[a-z][a-z0-9_]*", k):
            raise No(-32602, f"no param is named {json.dumps(k)}", at)
        if not all(map(plain, v if isinstance(v, list) else [v])):
            raise No(-32602, f"param {json.dumps(k)}: a plain value, or a list of them, without control characters", at)
    if method == "ctm.tenant.apply" and not params.get("plan"):
        raise No(-32602, "an apply here is of a plan someone was shown: give its id (ctm.tenant.plan)", at, ("plan", "required"))
    key = params.get("ssh_public_key")
    # one, or for an update a list of them
    if key is not None and not all(isinstance(k, str) and KEY.match(k) for k in (key if isinstance(key, list) else [key])):
        raise No(-32602, "that is not a public key (the .pub file's one line)", at, ("ssh_public_key", "invalid"))
    hashed = params.get("console_password_hash")
    if hashed is not None and not (isinstance(hashed, str) and HASH.fullmatch(hashed)):
        raise No(-32602, "that is not a sha512-crypt hash of a password ($6$...)", at, ("console_password_hash", "invalid"))
    if method == TERMINAL:
        params = {k: v for k, v in params.items() if v is not None}
        for k in params:
            if k not in TAKES:
                raise No(-32602, f"no param is named {json.dumps(k)}", at)
        for k, (kind, needed) in TAKES.items():
            if k not in params:
                if needed:
                    raise No(-32602, f"param {json.dumps(k)} is missing", at, (k, "required"))
            elif type(params[k]) is not kind or kind is int and not 0 < params[k] < 1000:
                raise No(-32602, f"param {json.dumps(k)} is {'text' if kind is str else 'a whole number, 1 to 999'}", at, (k, "invalid"))
    return at, method, params


def hidden(v, secret):
    """An answer without the secret it was asked with: what fails quotes its command line."""
    if isinstance(v, str):
        return v.replace(secret, "<sensitive>")
    if isinstance(v, list):
        return [hidden(x, secret) for x in v]
    return {k: hidden(x, secret) for k, x in v.items()} if isinstance(v, dict) else v


def own(method, result, one=None):
    """What the API says of itself, ctm's part alone; or that of one method."""
    if method == "anfs.version.show":
        return {k: v for k, v in result.items() if k != "tools"}
    result["methods"] = [m for m in result["methods"] if taken(m["name"]) and one in (None, m["name"])]
    for m in result["methods"]:
        if m["name"] == TERMINAL:
            # as it is here: these values and no others, and its first answer
            m["params"] = [p for p in m["params"] if p["name"] in TAKES]
            for p in m["params"]:
                p["schema"]["type"] = "string" if TAKES[p["name"]][0] is str else "integer"
            m["result"] = {"name": "result", "schema": {"type": "object", "properties": {"open": {"type": "boolean"}}}}
            continue
        m["params"] = [p for p in m.get("params", []) if m["name"] in ALLOWED and p["name"] not in KEPT.get(m["name"], ())]
        for p in m["params"]:
            if p["name"] == "console_password_hash":
                p["x-anfs-sensitive"] = True
    result["x-anfs-tools"] = {k: v for k, v in result.get("x-anfs-tools", {}).items() if k == "ctm"}
    return result


def failure(text, rc):
    """What a ctm that failed said last, as anfs rpc tells it: a No with its exit status."""
    why, data = f"exit {rc}", {}
    for line in text.splitlines():
        if line.startswith("next: "):
            data["next"] = line[6:].strip()
        elif line.strip():
            why = line.strip()
    try:
        d = json.loads(why)
        return No(rc, d["error"], None, (d["field"], d["code"]))
    except (ValueError, KeyError, TypeError):
        no = No(rc, why.removeprefix("ctm: "))
        no.data = {"exit": rc, **data}
        return no


class Caller:
    def __init__(self, conn):
        self.conn, self.lock, self.gone = conn, threading.Lock(), False
        conn.setsockopt(socket.SOL_SOCKET, socket.SO_SNDTIMEO, struct.pack("ll", SEND, 0))

    def send(self, message):
        with self.lock:
            if self.gone:
                return
            try:
                self.conn.sendall(json.dumps(message).encode() + b"\n")
            except OSError:
                self.gone = True

    def error(self, at, code, why, data=None):
        self.send({"jsonrpc": "2.0", "id": at, "error": {"code": code, "message": why, **({"data": data} if data else {})}})

    def serve(self):
        """Each line a call of its own; the connection ends when its caller has, and every call."""
        calls = []
        with self.conn, self.conn.makefile("rb") as lines:
            while True:
                try:
                    line = lines.readline(LINE + 1)
                except OSError:
                    break
                if not line:
                    break
                if len(line) > LINE:
                    self.error(None, -32600, f"a request is at most {LINE} bytes")
                    break
                if not line.strip():
                    continue
                try:
                    asked = request(line)
                except No as e:
                    self.error(e.at, e.code, str(e), e.data)
                    continue
                if asked is None:
                    continue
                if asked[1] == TERMINAL:
                    if self.terminal(lines, asked[0], asked[2], calls):
                        break
                    continue
                if not CALLS.acquire(blocking=False):
                    self.error(asked[0], -32003, "busy: too many calls at once")
                    continue
                calls = [c for c in calls if c.is_alive()] + [threading.Thread(target=self.call, args=asked)]
                calls[-1].start()
            for c in calls:
                c.join()

    def call(self, at, method, params):
        try:
            self.run(at, method, params)
        except (OSError, ValueError, KeyError, TypeError, AttributeError) as e:
            self.error(at, -32603, f"anfs rpc: {e}")
        finally:
            CALLS.release()

    def terminal(self, lines, at, params, calls):
        """An instance's console, on this connection to its end; whether it was opened."""
        for c in calls:
            c.join(1)
        if any(c.is_alive() for c in calls):
            self.error(at, -32600, "a terminal takes a connection of its own: calls are running on this one")
            return False
        if not TERMINALS.acquire(blocking=False):
            self.error(at, -32003, "busy: too many terminals are open")
            return False
        try:
            return self.console(lines, at, params)
        except No as e:
            self.error(at, e.code, str(e), e.data)
        except (OSError, ValueError) as e:
            self.error(at, -32603, f"ctm: {e}")
        finally:
            TERMINALS.release()
        return False

    def console(self, lines, at, params):
        pid, uid, _ = struct.unpack("3i", self.conn.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))
        said = [f"--{k}={params[k]}" for k in ("site", "cols", "rows") if k in params]
        with tempfile.TemporaryFile() as err:
            p = subprocess.Popen([CTM, "instance", "attach", "--json", *said, "--", params["tenant"], params["name"]],
                                 stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=err, start_new_session=True, cwd="/",
                                 env={**os.environ, "_CTM_TERMINAL_BY": f"process {pid} of user {uid}, by the door"})
            reader = threading.Thread(target=self.typed, args=(lines, p.stdin), daemon=True)
            try:
                # what ctm says of itself before it is open is no terminal's
                if not any(d.get("open") is True for d in map(spoken, p.stdout)):
                    p.stdin.close()
                    p.wait()
                    err.seek(0)
                    raise failure(err.read().decode(errors="replace"), p.returncode or 1)
                self.send({"jsonrpc": "2.0", "id": at, "result": {"open": True}})
                reader.start()
                why = "ctm ended without a word"
                for d in map(spoken, p.stdout):
                    if "end" in d:
                        why = d["end"]
                    if "end" in d or self.gone:
                        break
                    if "out" in d:
                        self.send({"out": d["out"]})
                self.send({"end": why})
            finally:
                # nobody listens to it any more, so it ends; its caller may have more to say, which is let go
                p.stdout.close()
                if reader.is_alive():
                    shut(self.conn, socket.SHUT_WR)
                    reader.join(2)
                    shut(self.conn, socket.SHUT_RD)
                try:
                    p.wait(5)
                except subprocess.TimeoutExpired:
                    os.killpg(p.pid, signal.SIGKILL)
                    p.wait()
                if reader.ident:
                    reader.join()
        return True

    @staticmethod
    def typed(lines, to):
        """The caller's lines to its terminal, which reads them; its end is the terminal's."""
        there = True
        try:
            while line := lines.readline(LINE + 1):
                try:
                    if there:
                        # one that is too long is no line of a terminal's
                        to.write(line if len(line) <= LINE else b"?\n")
                        to.flush()
                except (OSError, ValueError):
                    there = False
        except (OSError, ValueError):
            pass
        try:
            to.close()
        except OSError:
            pass

    def run(self, at, method, params):
        secret, env = params.get("console_password_hash"), {}
        if secret:
            # not an argument: those are in the list of processes, and an older anfs logs them
            params, env = {**params, "console_password_hash": "-"}, {"_CTM_CONSOLE_PASSWORD_HASH": secret}
        # an older anfs's discover takes no params: its answer is cut to the one here
        one = params.get("method") if method in ABOUT else None
        if one:
            params = {}
        grant, limit = ALLOWED.get(method, ("read", 60))
        asked = json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}, allow_nan=False)
        # a session of its own: what stops the door does not stop an apply
        with subprocess.Popen([shutil.which("anfs") or "anfs", "rpc", "--grant", grant], stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE, start_new_session=True, cwd="/",
                              env={**os.environ, **env, "ANFS_RPC_TIMEOUT": str(limit)}) as p:
            p.stdin.write(asked.encode() + b"\n")
            p.stdin.close()
            answered = False
            # to its last line, whoever listens
            for line in p.stdout:
                try:
                    said = json.loads(line)
                except ValueError:
                    continue
                if "id" in said:
                    answered, said["id"] = True, at
                    if method in ABOUT and "result" in said:
                        said["result"] = own(method, said["result"], one)
                else:
                    said["params"]["id"] = at
                self.send(hidden(said, secret) if secret else said)
        if not answered:
            self.error(at, -32603, "anfs rpc ended without an answer")


def spoken(line):
    """A line of a ctm's as an object; {} when it is none."""
    try:
        d = json.loads(line)
    except ValueError:
        return {}
    return d if isinstance(d, dict) else {}


def shut(conn, how):
    try:
        conn.shutdown(how)
    except OSError:
        pass


def join(path):
    """stdin to the door and the door to stdout, each to its end. The caller's end is passed on and the answers still
    come; the door's end is the end, whatever the caller does."""
    with socket.socket(socket.AF_UNIX) as s:
        try:
            s.connect(path)
        except OSError as e:
            sys.exit(f"ctm: the door is not open here: {e.strerror} (ctm door up)")

        def typed():
            try:
                while b := os.read(0, 65536):
                    s.sendall(b)
            except OSError:
                pass
            shut(s, socket.SHUT_WR)

        threading.Thread(target=typed, daemon=True).start()
        try:
            while b := s.recv(65536):
                while b:
                    b = b[os.write(1, b):]
        except OSError:
            pass  # nobody listens, or the door is gone
    # at once: the other thread may be in a read that has no end
    os._exit(0)


def answers(path):
    with socket.socket(socket.AF_UNIX) as s:
        s.settimeout(3)
        try:
            s.connect(path)
            s.sendall(b"?\n")
            return b"-32700" in s.recv(1024)
        except OSError:
            return False


def door(path):
    if answers(path):
        sys.exit(f"ctm: a door is open already: {path}")
    was = os.umask(0o077)
    where = os.path.dirname(path)
    os.makedirs(where, exist_ok=True)
    os.chmod(where, 0o700)
    if os.path.lexists(path):
        os.remove(path)
    with socket.socket(socket.AF_UNIX) as s:
        s.bind(path)
        os.chmod(path, 0o600)
        os.umask(was)
        s.listen()
        while True:
            threading.Thread(target=Caller(s.accept()[0]).serve, daemon=True).start()


if __name__ == "__main__":
    if sys.argv[1] == "open":
        CTM = sys.argv[3]
        door(sys.argv[2])
    elif sys.argv[1] == "join":
        join(sys.argv[2] if len(sys.argv) > 2 else
             (os.environ.get("XDG_RUNTIME_DIR") or f"/run/user/{os.getuid()}") + "/anfs/sockets/ctm.sock")
    elif sys.argv[1] == "ask":
        sys.exit(not answers(sys.argv[2]))
    else:
        print("\n".join([*ALLOWED, TERMINAL]))
