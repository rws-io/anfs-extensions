#!/usr/bin/env python3
"""pxe.py: which nodes PXE may install, on the site's backplane. The standard library only (the
host's python3). <dir> is cim's own directory on the host (the settings, the armed nodes' records).
What a node fetches is in the netboot container, /config/cim/www, served over HTTP at /cim/: the
image gives /config to its own user at every start, so it is written through pcm exec.

  pxe.py arm <dir> <host> <mac> <preseed> [--hours N]
      One install for one node. In this order: its preseed under a name nobody can guess, the
      record (armed/<mac>.json), the MAC in dnsmasq's hosts file (the proxy-DHCP offer), and last,
      whole, its boot script. Arming it again replaces the last one.
  pxe.py disarm <dir> <mac>
      The offer, then the boot script and the preseed, then the record: one that stops half way
      keeps the record, and watch goes on with it. Prints "disarmed" or "not armed".
  pxe.py watch <dir> [--once]
      The service that disarms: a node whose preseed was fetched (nginx's log), or whose time is up.
  pxe.py list <dir>
      The armed nodes, a JSON list: {host, mac, until}.
  pxe.py check <address> <http port> <tftp port> <tftp file> <sha256>
      What a node would ask for, asked here: /cim/ok over HTTP, iPXE over TFTP. A JSON list of
      what is wrong.

<dir>/settings.json (the kind's playbook writes it): url (http://<address>:<port>/cim), release (the
installer's directory under www/debian), hosts_file, log (nginx's, for /cim/), exec (the command
that runs one in the container), hup (the one that has dnsmasq read hosts_file again).

Why the fetch disarms: the boot script loads the installer's kernel, its initrd and then the
preseed, all into the node's memory, before the installer starts and long before it writes to the
disk. Once the preseed has been sent, the server is not needed again, so nothing the node does
later, a reboot into PXE included, can start a second install. A run that dies before that leaves
the node armed until its time is up, never longer.
"""

import fcntl
import hashlib
import json
import os
import re
import secrets
import socket
import struct
import subprocess
import sys
import time
import urllib.request

WWW = "/config/cim/www"
MAC = re.compile(r"^[0-9a-f]{2}(:[0-9a-f]{2}){5}$")


def _mac(mac):
    mac = mac.strip().lower()
    if not MAC.match(mac):
        sys.exit("pxe.py: %s is not a MAC" % mac)
    return mac


def _write(path, text, mode=0o644):
    """Whole or not at all: a reader never sees half of it"""
    tmp = "%s.%s.tmp" % (path, os.getpid())
    with open(tmp, "w") as f:
        f.write(text)
    os.chmod(tmp, mode)
    os.replace(tmp, path)


FAILED = (OSError, subprocess.SubprocessError)


class Armed(object):
    def __init__(self, top):
        self.top = top
        with open(os.path.join(top, "settings.json")) as f:
            self.set = json.load(f)

    def path(self, *parts):
        return os.path.join(self.top, *parts)

    def script(self, mac):
        return "%s/boot/%s.ipxe" % (WWW, mac.replace(":", ""))

    def record(self, mac):
        return self.path("armed", mac.replace(":", "") + ".json")

    def preseed(self, token):
        return "%s/preseed/%s.cfg" % (WWW, token)

    def inside(self, *argv, **kw):
        subprocess.run(self.set["exec"] + list(argv), check=True, stdout=subprocess.DEVNULL, timeout=60, **kw)

    def put(self, path, data):
        """A file in the container, whole or not at all: a reader never sees half of it"""
        self.inside("sh", "-euc", 'mkdir -p "${1%/*}"; cat > "$1.tmp"; chmod 644 "$1.tmp"; mv "$1.tmp" "$1"',
                    "sh", path, input=data)

    def lock(self):
        f = open(self.path("armed", ".lock"), "w")
        fcntl.flock(f, fcntl.LOCK_EX)
        return f

    def offers(self):
        """dnsmasq's hosts file from the records, read again by dnsmasq when it changed"""
        text = "# cim (kinds/pcm-netboot): the nodes PXE may install now. Written by pxe.py.\n"
        text += "".join("%s,set:cim-armed\n" % r["mac"] for r in listed(self.top) if not r.get("off"))
        try:
            with open(self.set["hosts_file"]) as f:
                same = f.read() == text
        except FileNotFoundError:
            same = False
        if not same:
            _write(self.set["hosts_file"], text)
        subprocess.run(self.set["hup"], check=True, stdout=subprocess.DEVNULL, timeout=60)

    def arm(self, host, mac, preseed, hours):
        with open(preseed, "rb") as f:
            data = f.read()
        with self.lock():
            self._disarm(mac)
            rec = {"host": host, "mac": mac, "token": secrets.token_hex(16), "size": len(data),
                   "until": int(time.time() + hours * 3600)}
            self._save(rec)
            try:
                self.put(self.preseed(rec["token"]), data)
                self.offers()
                self.put(self.script(mac), self.ipxe(host, rec["token"]).encode())
            except BaseException:
                try:
                    self._disarm(mac)
                except FAILED:
                    pass  # its record says off: watch goes on with it
                raise
        return rec["until"]

    def _save(self, rec):
        _write(self.record(rec["mac"]), json.dumps(rec) + "\n", 0o600)

    def ipxe(self, host, token):
        url, rel = self.set["url"], self.set["release"]
        return "\n".join([
            "#!ipxe",
            "# %s, armed by cim (cim device prepare). Any failure leaves iPXE, and the firmware goes on" % host,
            "# to its next boot entry: the disk. The preseed is last: its fetch disarms the node.",
            # panic: a kernel that stops reboots too (its preseed does it for an installer that hangs)
            "kernel %s/debian/%s/linux priority=critical panic=60 initrd=initrd.magic || exit 1" % (url, rel),
            "initrd %s/debian/%s/initrd.gz || exit 1" % (url, rel),
            "initrd --name preseed.cfg %s/preseed/%s.cfg /preseed.cfg || exit 1" % (url, token),
            "boot || exit 1",
        ]) + "\n"

    def _disarm(self, mac):
        try:
            with open(self.record(mac)) as f:
                rec = json.load(f)
        except FileNotFoundError:
            return False
        rec["off"] = True
        self._save(rec)
        failed = None
        for step in (self.offers, lambda: self.inside("rm", "-f", self.script(mac), self.preseed(rec["token"]))):
            try:
                step()
            except FAILED as e:
                failed = e
        if failed:
            raise failed
        os.unlink(self.record(mac))
        return True

    def disarm(self, mac):
        with self.lock():
            return self._disarm(mac)

    def sweep(self):
        """Disarm what was fetched or is out of time; returns [(host, why)]"""
        done = []
        recs = listed(self.top)
        if not recs:
            return done
        try:
            with open(self.set["log"], errors="replace") as f:
                log = f.read()
        except OSError:
            log = ""
        for r in recs:
            # nginx logs a request once it is over, with the bytes it sent: all of them, a 200
            sent = re.findall(r'"GET /cim/preseed/%s\.cfg [^"]*" 200 (\d+)' % r["token"], log)
            fetched = any(int(n) >= r["size"] for n in sent)
            if fetched or r.get("off") or time.time() >= r["until"]:
                try:
                    self.disarm(r["mac"])
                except FAILED as e:
                    print("pxe.py: %s: %s; again in a moment" % (r["host"], e), file=sys.stderr, flush=True)
                    continue
                done.append((r["host"], "its install started" if fetched else "its time was up"))
        return done


def listed(top):
    out = []
    d = os.path.join(top, "armed")
    for name in sorted(os.listdir(d)):
        if name.endswith(".json"):
            try:
                with open(os.path.join(d, name)) as f:
                    out.append(json.load(f))
            except (OSError, ValueError):
                continue
    return out


def tftp_get(address, port, name):
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.settimeout(3)
    out, block = b"", 1
    try:
        s.sendto(struct.pack(">H", 1) + name.encode() + b"\0octet\0", (address, port))
        while True:
            msg, peer = s.recvfrom(1024)
            op, n = struct.unpack(">HH", msg[:4])
            if op == 5:
                raise OSError(msg[4:].rstrip(b"\0").decode(errors="replace"))
            if op != 3:
                raise OSError("answer %s" % op)
            s.sendto(struct.pack(">HH", 4, n), peer)
            if n == block & 0xFFFF:
                out, block = out + msg[4:], block + 1
                if len(msg) < 516:
                    return out
    finally:
        s.close()


def check(address, http, tftp, name, sha):
    bad = []
    url = "http://%s:%s/cim/ok" % (address, http)
    try:
        opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
        if opener.open(url, timeout=5).read().strip() != b"cim":
            bad.append("%s is not cim's" % url)
    except OSError as e:
        bad.append("%s: %s" % (url, e))
    try:
        if hashlib.sha256(tftp_get(address, tftp, name)).hexdigest() != sha:
            bad.append("tftp://%s:%s/%s is not the iPXE cim pins" % (address, tftp, name))
    except OSError as e:
        bad.append("tftp://%s:%s/%s: %s" % (address, tftp, name, e or "no answer"))
    return bad


def main(argv):
    if len(argv) < 2:
        sys.stderr.write(__doc__)
        return 2
    cmd, args = argv[0], argv[1:]
    if cmd == "arm" and (len(args) == 4 or len(args) == 6 and args[4] == "--hours"):
        until = Armed(args[0]).arm(args[1], _mac(args[2]), args[3], float(args[5]) if len(args) == 6 else 2.0)
        print(time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(until)))
    elif cmd == "disarm" and len(args) == 2:
        print("disarmed" if Armed(args[0]).disarm(_mac(args[1])) else "not armed")
    elif cmd == "watch" and args[1:] in ([], ["--once"]):
        while True:
            try:
                for host, why in Armed(args[0]).sweep():
                    print("%s disarmed: %s" % (host, why), flush=True)
            except FAILED as e:
                print("pxe.py: %s" % e, file=sys.stderr, flush=True)
            if "--once" in args:
                break
            time.sleep(2)
    elif cmd == "list" and len(args) == 1:
        print(json.dumps([{k: r[k] for k in ("host", "mac", "until")} for r in listed(args[0])]))
    elif cmd == "check" and len(args) == 5:
        print(json.dumps(check(args[0], int(args[1]), int(args[2]), args[3], args[4])))
    else:
        sys.stderr.write(__doc__)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
