#!/usr/bin/env python3
"""image-node.py's tests: what a node does to save a tenant's VM as an image, with stand-ins for Proxmox, ZFS, qemu-img
and systemd-run (a directory of commands on PATH, which keep what there is in $FAKE), and its cleaning,
on a tree of files in the place of libguestfs's guest. The standard library only. image.bats runs them; with real
disks it is tried by hand on a node.
"""
import fnmatch
import json
import os
import pathlib
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import types
import unittest

SCRIPT = pathlib.Path(__file__).parent.parent / "home/.local/lib/anfs/tools/cim/sh/image-node.py"
node = types.ModuleType("node")
exec(compile(SCRIPT.read_text(), "image-node", "exec"), node.__dict__)

# One command in many names: what there is, is a file in $FAKE; each call is a line of $FAKE/log
FAKE = r'''#!/usr/bin/env python3
import json, os, pathlib, re, subprocess, sys, time
me, a, d = os.path.basename(sys.argv[0]), sys.argv[1:], pathlib.Path(os.environ["FAKE"])
with open(d / "log", "a") as f: f.write(" ".join([me, *[x for x in a if len(x) < 200]]) + "\n")
state = json.loads((d / "state").read_text())
def save(): (d / "state").write_text(json.dumps(state))
def no(why): print(why, file=sys.stderr); sys.exit(1)
if state.get("fail") == me: no(f"{me} fails")
if state.get("slow") == me: time.sleep(3)
if me == "hostname": print("n1")
elif me == "pvesh":
    p = a[1]
    if p == "/pools":
        m = state["pools"].get(a[3]); print(json.dumps([{"members": m}])) if m is not None else no("no such pool")
    elif re.fullmatch(r"/storage/nas", p): print(json.dumps({"type": "nfs", "content": "import", "path": str(d / "nas")}))
    elif re.fullmatch(r"/storage/zfs", p): print(json.dumps({"type": "zfspool", "content": "images", "pool": "tank"}))
    elif p.endswith("/storage/nas/status"): print('{"active": 1}')
    elif p.endswith("/status/current"): print(json.dumps({"status": state["vm"]}))
    elif p.endswith("/config"): print(json.dumps(state["config"]))
    else: no(p)
elif me == "qm":
    if a[0] == "shutdown":
        if state.get("deaf"): no("VM quit/powerdown failed - got timeout")
        state["vm"] = "stopped"
    else:
        if state["vm"] == "running": no("already running")
        state["vm"] = "running"
    save()
elif me == "zfs":
    sets = state["zfs"]
    if a[0] == "get": print({"volsize": 5 << 30, "logicalreferenced": state.get("used", 100 << 20), "available": state.get("available", 1 << 40)}[a[3]])
    elif a[0] == "list":
        if a[1:3] == ["-t", "all"]: a[3] in sets or no("does not exist")
        else: print("\n".join(s for s in sets if ("@" in s) == ("snapshot" in a)))
    elif a[0] == "snapshot": state["vm"] == "stopped" or state.get("off") or no("the VM runs"); sets.append(a[1]); save()
    elif a[0] == "clone": "volmode=dev" in a or no("partitions"); sets.append(a[-1]); save(); link = d / "zvol" / a[-1]; link.parent.mkdir(parents=True, exist_ok=True); late = state.get("late", 0); late is None or subprocess.Popen(["sh", "-c", 'sleep "$1"; ln -s "$2" "$3"', "sh", str(late), str(d / "zd80"), str(link)], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    elif a[0] == "destroy": sets.remove(a[1]); save(); (d / "zvol" / a[1]).unlink(missing_ok=True)
elif me == "systemd-run":
    sys.stdin.read(); print(state.get("cleaned", '{"ok": true, "system": "debian 13.8"}'))
elif me == "qemu-img":
    if a[0] == "convert": pathlib.Path(a[-1]).write_bytes(b"image")
    else: print(json.dumps({"format": "qcow2", "virtual-size": 5 << 30, **state.get("info", {})}))
'''


class Node(unittest.TestCase):
    def setUp(self):
        self.d = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.d)
        (self.d / "bin").mkdir()
        (self.d / "nas/import").mkdir(parents=True)
        (self.d / "nas/import/debian-13.qcow2").write_text("the site's")
        for c in ("hostname", "pvesh", "qm", "zfs", "systemd-run", "systemctl", "qemu-img", "udevadm"):
            f = self.d / "bin" / c
            f.write_text(FAKE)
            f.chmod(0o755)
        self.env = {**os.environ, "FAKE": str(self.d), "PATH": f"{self.d}/bin:{os.environ['PATH']}", "_CIM_IMAGE_LOCK": str(self.d / "lock"), "_CIM_IMAGE_TICK": "0.02", "_CIM_IMAGE_ZVOLS": str(self.d / "zvol")}
        self.state = {"pools": {"ctm/demo": [{"vmid": 4300101, "type": "qemu", "node": "n1"}], "ctm/acme": [{"vmid": 4300201, "type": "qemu", "node": "n1"}]},
                      "vm": "running", "config": {"virtio0": "zfs:vm-4300101-disk-0,size=5G", "ide2": "zfs:vm-4300101-cloudinit,media=cdrom"},
                      "zfs": ["tank/vm-4300101-disk-0"]}

    def go(self, *args, **state):
        (self.d / "state").write_text(json.dumps({**self.state, **state}))
        p = self.start(*args)
        out = json.loads(p.communicate()[0].splitlines()[-1])
        self.after()
        return out

    def start(self, *args):
        send = "import sys; s = sys.stdin.read(); exec(compile(s, 'image-node', 'exec'), {'__name__': '__main__', 'SRC': s})"
        p = subprocess.Popen([sys.executable, "-I", "-c", send, *args], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, env=self.env)
        p.stdin.write(SCRIPT.read_text())
        p.stdin.close()
        p.stdin = None
        return p

    def after(self):
        self.now = json.loads((self.d / "state").read_text())
        self.files = sorted(f.name for f in (self.d / "nas/import").iterdir())
        self.log = (self.d / "log").read_text() if (self.d / "log").exists() else ""

    def begun(self, command):
        """Until the command has been called once more than now."""
        log = self.d / "log"
        had = len(re.findall(rf"(?m)^{command} ", log.read_text())) if log.exists() else 0
        for _ in range(600):
            if log.exists() and len(re.findall(rf"(?m)^{command} ", log.read_text())) > had:
                return
            time.sleep(0.05)
        self.fail(f"{command} was not called")

    def nothing_left(self, files=("debian-13.qcow2",), vm="running"):
        self.assertEqual(self.now["zfs"], ["tank/vm-4300101-disk-0"])
        self.assertEqual(self.files, list(files))
        self.assertEqual(self.now["vm"], vm)
        self.assertEqual((self.d / "nas/import/debian-13.qcow2").read_text(), "the site's")

    def test_saved(self):
        r = self.go("create", "4300101", "demo", "base", "nas")
        self.assertEqual([r["ok"], r["disk"], r["system"]], [True, 5 << 30, "debian 13.8"], r)
        self.nothing_left(["ctm.demo.base.qcow2", "debian-13.qcow2"])
        for p in ("PrivateNetwork=yes", "DynamicUser=yes", "RuntimeMaxSec=600", "MemoryMax=1536M", "DevicePolicy=closed"):
            self.assertIn(p, self.log)
        self.assertRegex(self.log, r"qemu-img convert .*-O qcow2 -c .*/\.cim-image\.n1\.demo\.base\.part")
        # a VM that was off stays so, and is not touched
        r = self.go("create", "4300101", "demo", "off", "nas", vm="stopped")
        self.assertTrue(r["ok"], r)
        self.assertEqual(self.now["vm"], "stopped")

    def test_never_over_a_file(self):
        self.go("create", "4300101", "demo", "base", "nas")
        (self.d / "nas/import/ctm.demo.base.qcow2").write_text("mine")
        r = self.go("create", "4300101", "demo", "base", "nas")
        self.assertEqual(r["code"], "taken")
        self.assertEqual((self.d / "nas/import/ctm.demo.base.qcow2").read_text(), "mine")
        self.nothing_left(["ctm.demo.base.qcow2", "debian-13.qcow2"])

    def test_whose(self):
        """Another tenant's VM, one in no pool of ctm's and one that is not there are told the same."""
        said = set()
        for vmid in ("4300201", "1041", "4300199"):
            r = self.go("create", vmid, "demo", "base", "nas")
            self.assertEqual(r["code"], "unknown")
            said.add(r["why"].replace(vmid, "N"))
            self.nothing_left()
        self.assertEqual(said, {"demo has no VM N"})
        self.assertEqual(self.go("create", "4300101", "nobody", "base", "nas")["code"], "unknown")
        self.assertNotIn("qm ", self.log)
        self.assertEqual(self.go("where", "4300101", "demo"), {"ok": True, "node": "n1"})
        self.assertEqual(self.go("where", "4300101", "acme")["code"], "unknown")

    def test_forms(self):
        bad = ("", "../x", "a/b", "a.b", "a b", "a;id", "$(id)", "a\nb", "a\n", "-x", "A", "a" * 41, "debian-13.qcow2", "%2e")
        for v in bad:
            for args in (("create", "4300101", "demo", v, "nas"), ("create", "4300101", v, "base", "nas"), ("create", v, "demo", "base", "nas"),
                         ("remove", "demo", v, "nas"), ("remove", v, "base", "nas"), ("where", v, "demo"), ("where", "4300101", v)):
                self.assertEqual(self.go(*args)["code"], "invalid", args)
        for v in ("nas; id", "../nas", "", "-x"):
            self.assertEqual(self.go("remove", "demo", "base", v)["code"], "invalid", v)
        self.assertEqual(self.log, "")
        self.nothing_left()

    def test_disks(self):
        for config in ({"virtio0": "zfs:vm-4300101-disk-0", "scsi1": "zfs:vm-9-disk-0"}, {"virtio0": "zfs:vm-4300201-disk-0"}, {"virtio0": "/dev/sda"},
                       {"virtio0": "zfs:vm-4300101-disk-0", "lock": "migrate"}, {}):
            self.assertIn(self.go("create", "4300101", "demo", "base", "nas", config=config)["code"], ("refused", "busy"), config)
            self.nothing_left()

    def test_failures(self):
        """Wherever it fails, the VM runs and nothing is left."""
        for state, code in (({"fail": "systemd-run"}, "failed"), ({"fail": "qemu-img"}, "failed"), ({"fail": "udevadm"}, "failed"), ({"deaf": True}, "unresponsive"),
                            ({"available": 1 << 20}, "exhausted"), ({"cleaned": '{"ok": false, "code": "unclean", "why": "encrypted"}'}, "unclean"),
                            ({"cleaned": "no JSON"}, "failed"), ({"cleaned": '{"ok": "yes"}'}, "failed"),
                            # a qcow2 that is not whole in itself
                            ({"info": {"backing-filename": "/etc/shadow"}}, "failed"), ({"info": {"format-specific": {"data": {"data-file": "/etc/shadow"}}}}, "failed"),
                            ({"info": {"virtual-size": 1}}, "failed"), ({"info": {"format": "raw"}}, "failed")):
            r = self.go("create", "4300101", "demo", "base", "nas", **state)
            self.assertEqual([r["ok"], r["code"]], [False, code], state)
            self.nothing_left()

    def test_late_device(self):
        """ZFS makes the clone's device after the command has ended: it is waited for, and a path that is none is never used."""
        r = self.go("create", "4300101", "demo", "base", "nas", late=0.3)
        self.assertTrue(r["ok"], r)
        self.assertIn(f"DeviceAllow={self.d.resolve()}/zd80 rw", self.log)
        r = self.go("create", "4300101", "demo", "never", "nas", late=None)
        self.assertEqual([r["code"], "did not make the device" in r["why"]], ["failed", True], r)
        self.nothing_left(["ctm.demo.base.qcow2", "debian-13.qcow2"])

    def test_full(self):
        """No room on the NAS: refused before the VM is touched."""
        need = shutil.disk_usage(self.d).free * 2
        r = self.go("create", "4300101", "demo", "base", "nas", used=need)
        self.assertEqual(r["code"], "exhausted")
        self.assertNotIn("qm ", self.log)
        self.nothing_left()

    def test_stopped_by_a_signal(self):
        for slow in ("qm", "zfs", "systemd-run", "qemu-img"):
            (self.d / "state").write_text(json.dumps({**self.state, "slow": slow}))
            p = self.start("create", "4300101", "demo", "base", "nas")
            self.begun(slow)
            p.send_signal(signal.SIGTERM)
            r = json.loads(p.communicate()[0].splitlines()[-1])
            self.after()
            self.assertEqual([r["ok"], r["why"]], [False, "it was stopped"], slow)
            self.nothing_left()

    def test_killed_then_the_next(self):
        left = ["tank/vm-4300101-disk-0", "tank/vm-4300101-disk-0@cim-image", "tank/cim-image-4300101"]
        (self.d / "nas/import/.cim-image.n1.demo.old.part").write_text("half")
        (self.d / "nas/import/.cim-image.n2.demo.other.part").write_text("another node's, at work")
        r = self.go("create", "4300101", "demo", "base", "nas", zfs=left)
        self.assertTrue(r["ok"], r)
        self.assertIn("systemctl stop cim-image.service", self.log)
        self.nothing_left([".cim-image.n2.demo.other.part", "ctm.demo.base.qcow2", "debian-13.qcow2"])

    def test_two_at_once(self):
        (self.d / "state").write_text(json.dumps({**self.state, "slow": "systemd-run"}))
        p = self.start("create", "4300101", "demo", "one", "nas")
        self.begun("systemd-run")
        r = json.loads(self.start("create", "4300101", "demo", "two", "nas").communicate()[0])
        self.assertEqual(r["code"], "locked")
        self.assertTrue(json.loads(p.communicate()[0].splitlines()[-1])["ok"])
        self.after()
        self.nothing_left(["ctm.demo.one.qcow2", "debian-13.qcow2"])

    def test_removed(self):
        for f in ("ctm.demo.base.qcow2", "ctm.acme.base.qcow2", "ctm.acme.gold.qcow2"):
            (self.d / "nas/import" / f).write_text("x")
        self.assertTrue(self.go("remove", "demo", "base", "nas")["ok"])
        for name in ("base", "gold", "debian-13"):
            self.assertEqual(self.go("remove", "demo", name, "nas")["code"], "unknown")
        self.assertEqual(self.files, ["ctm.acme.base.qcow2", "ctm.acme.gold.qcow2", "debian-13.qcow2"])


class Guest:
    """What clean() and opened() use of libguestfs, on a directory: as there, a link leads only within the guest."""

    def __init__(self, root, **facts):
        self.root = root
        self.facts = {"roots": ["/dev/sda1"], "distro": "debian", "type": "linux", "lvs": [], "mounts": {"/": "/dev/sda1", "/boot/efi": "/dev/sda15"},
                      "fs": {"/dev/sda1": "ext4", "/dev/sda15": "vfat", "/dev/sda14": "unknown"}, "gpt": "21686148-6449-6E6F-744E-656564454649", **facts}
        self.zeroed = []

    def at(self, p, last=False):
        """The file of a guest's path; links on the way are the guest's own, the last one too when asked."""
        parts, out, hops = [x for x in p.split("/") if x], [], 0
        while parts:
            x = parts.pop(0)
            if x == "..":
                out = out[:-1]
                continue
            f = os.path.join(self.root, *out, x)
            if os.path.islink(f) and (parts or last):
                hops += 1
                if hops > 20:
                    raise RuntimeError("too many links")
                to = os.readlink(f)
                parts = [y for y in to.split("/") if y] + parts
                out = [] if to.startswith("/") else out
                continue
            out.append(x)
        return os.path.join(self.root, *out)

    def inspect_os(self): return self.facts["roots"]
    def inspect_get_type(self, _): return self.facts["type"]
    def inspect_get_distro(self, _): return self.facts["distro"]
    def inspect_get_major_version(self, _): return 13
    def inspect_get_minor_version(self, _): return 8
    def inspect_get_mountpoints(self, _): return self.facts["mounts"]
    def lvs(self): return self.facts["lvs"]
    def mount(self, device, point): pass
    def canonical_device_name(self, d): return d
    def list_filesystems(self): return self.facts["fs"]
    def part_to_dev(self, d): return "/dev/sda"
    def part_to_partnum(self, d): return 14
    def part_get_gpt_type(self, d, n): return self.facts["gpt"]
    def vfs_uuid(self, d): return "u"
    def zero_device(self, d): self.zeroed.append(d)
    def mkswap(self, d, uuid=None): self.zeroed.append((d, uuid))
    def mkswap_file(self, f): self.zeroed.append(f)
    def glob_expand_opts(self, p, directoryslash=True):
        d, n = os.path.split(p)
        if "*" in d or "[" in d:
            return [x for e in self.glob_expand_opts(d) for x in self.glob_expand_opts(f"{e}/{n}")]
        at = self.at(d, True)
        return [f"{d}/{x}" for x in sorted(os.listdir(at)) if fnmatch.fnmatchcase(x, n) and (n[0] == "." or x[0] != ".")] if os.path.isdir(at) else []
    def rm_rf(self, p):
        f = self.at(p)
        if os.path.isdir(f) and not os.path.islink(f): shutil.rmtree(f)
        elif os.path.lexists(f): os.unlink(f)
    def rm(self, p): os.unlink(self.at(p))
    def is_dir(self, p, followsymlinks=False):
        f = self.at(p, followsymlinks)
        return os.path.isdir(f) and not os.path.islink(f)
    def is_file(self, p, followsymlinks=False):
        f = self.at(p, followsymlinks)
        return os.path.isfile(f) and not os.path.islink(f)
    def ls(self, p): return sorted(os.listdir(self.at(p, True)))
    def find(self, p):
        r = self.at(p, True)
        return [os.path.relpath(os.path.join(d, x), r) for d, ds, fs in os.walk(r) for x in ds + fs]
    def realpath(self, p): return "/" + os.path.relpath(self.at(p, True), self.root)
    def read_file(self, p): return pathlib.Path(self.at(p, True)).read_bytes()
    def write(self, p, b): pathlib.Path(self.at(p, True)).write_bytes(b)
    def chmod(self, m, p): os.chmod(self.at(p, True), m)
    def truncate(self, p): open(self.at(p), "w").close()
    def filesize(self, p): return os.path.getsize(self.at(p))
    def fill(self, c, n, p): pathlib.Path(self.at(p)).write_bytes(bytes([c]) * n)


class Clean(unittest.TestCase):
    def setUp(self):
        self.d = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.d)
        self.root = self.d / "guest"
        self.put("/etc/passwd", "root:x:0:0:root:/root:/bin/bash\ndebian:x:1000:1000::/home/debian:/bin/bash\nsvc:$6$old$hash:999:999::/srv/app:/bin/sh\n")
        self.put("/etc/shadow", "root:*:1::::::\ndebian:$6$salt$hash:1:0:99999:7:::\nold::1::::::\nsvc:!:1::::::\n")
        self.put("/etc/machine-id", "abc\n")
        self.put("/etc/hostname", "web1\n")

    def put(self, p, text="MARK"):
        f = self.root / p.lstrip("/")
        f.parent.mkdir(parents=True, exist_ok=True)
        f.write_text(text)

    def text(self, p):
        return (self.root / p.lstrip("/")).read_text()

    def clean(self, **facts):
        g = Guest(str(self.root), **facts)
        node.clean(g)
        return g

    def there(self):
        return sorted("/" + str(f.relative_to(self.root)) for f in self.root.rglob("*") if f.is_file())

    def test_every_thing_on_the_list(self):
        """Each of what is not to go into an image, by itself; what an image is for stays."""
        gone = """/etc/ssh/ssh_host_ed25519_key /etc/ssh/ssh_host_rsa_key.pub /var/lib/dbus/machine-id /var/lib/systemd/random-seed
            /var/lib/systemd/credential.secret /var/lib/cloud/instance/user-data.txt /var/lib/cloud/data/x /etc/netplan/50-cloud-init.yaml
            /etc/network/interfaces.d/50-cloud-init /etc/systemd/network/10-cloud-init-eth0.network /etc/ssh/sshd_config.d/50-cloud-init.conf
            /etc/udev/rules.d/70-persistent-net.rules /etc/sudoers.d/90-cloud-init-users /var/lib/dhcp/dhclient.leases /var/lib/dhcpcd/eth0.lease
            /var/lib/NetworkManager/x.lease /root/.ssh/authorized_keys /root/.ssh/id_ed25519 /home/debian/.ssh/authorized_keys /home/debian/.ssh/known_hosts
            /srv/app/.ssh/id_rsa /home/gone/.ssh/id_rsa /root/.bash_history /home/debian/.bash_history /home/debian/.python_history /home/debian/.zsh_history
            /home/debian/.lesshst /home/debian/.viminfo /home/debian/.wget-hsts /etc/shadow- /etc/passwd- /etc/group- /etc/gshadow- /var/log/journal/abc/system.journal
            /var/log/syslog.1 /var/log/dpkg.log.2.gz /var/log/apt/history.log.1.gz /var/log/cloud-init-output.log /tmp/x /tmp/.y /var/tmp/z
            /var/lib/systemd/coredump/core.x /var/crash/x /var/spool/mail/debian /var/mail/root""".split()
        stays = "/usr/local/bin/surf /home/debian/.bashrc /etc/ssh/sshd_config /etc/sudoers.d/README /etc/cron.d/app /srv/app/config /etc/network/interfaces".split()
        for f in gone:
            with self.subTest(f):
                self.put(f)
                self.clean()
                self.assertFalse((self.root / f.lstrip("/")).exists())
        for f in gone + stays + ["/var/log/auth.log", "/var/log/app/x.log"]:
            self.put(f)
        self.clean()
        self.assertEqual(self.there(), sorted(stays + ["/etc/hostname", "/etc/machine-id", "/etc/passwd", "/etc/shadow", "/var/log/app/x.log", "/var/log/auth.log"]))
        for f in stays:
            self.assertEqual(self.text(f), "MARK")
        for f in ("/var/log/auth.log", "/var/log/app/x.log", "/etc/machine-id"):
            self.assertEqual(self.text(f), "")
        self.assertEqual(self.text("/etc/hostname"), "localhost\n")

    def test_passwords(self):
        self.clean()
        self.assertEqual(self.text("/etc/shadow"), "root:*:1::::::\ndebian:!:1:0:99999:7:::\nold:!:1::::::\nsvc:!:1::::::\n")
        self.assertEqual(self.text("/etc/passwd"), "root:x:0:0:root:/root:/bin/bash\ndebian:x:1000:1000::/home/debian:/bin/bash\nsvc:!:999:999::/srv/app:/bin/sh\n")
        self.assertEqual((self.root / "etc/shadow").stat().st_mode & 0o777, 0o640)

    def test_swap(self):
        self.put("/swap", "SECRET")
        self.put("/etc/fstab", "/swap none swap sw 0 0\n/dev/sda5 none swap sw 0 0\n/etc/hostname / ext4\n")
        g = self.clean(fs={"/dev/sda1": "ext4", "/dev/sda5": "swap"})
        self.assertEqual(self.text("/swap"), "\0" * 6)
        self.assertEqual(g.zeroed, ["/swap", "/dev/sda5", ("/dev/sda5", "u")])

    def test_links_that_point_outside(self):
        """The guest's links lead into the guest: what is beside it is as it was."""
        host = self.d / "host"
        host.mkdir()
        (host / "secret").write_text("host")
        for p, to in (("/var/log", host), ("/var/crash", host), ("/root/.ssh", host), ("/var/lib/cloud", "../../../../../host"), ("/home/debian/.bash_history", host / "secret")):
            f = self.root / p.lstrip("/")
            f.parent.mkdir(parents=True, exist_ok=True)
            os.symlink(to, f)
        (self.root / "etc/machine-id").unlink()
        os.symlink(host / "secret", self.root / "etc/machine-id")
        self.put("/etc/passwd", "a:x:1:1::/home/*:/bin/sh\nb:x:1:1::/../../host:/bin/sh\nc:x:1:1::relative:/bin/sh\n")
        self.clean()
        self.assertEqual((host / "secret").read_text(), "host")
        self.assertFalse(os.path.islink(self.root / "etc/machine-id"))

    def test_what_is_refused(self):
        ok = Guest("/")
        self.assertEqual(node.opened(ok), "debian 13.8")
        for facts, why in (({"roots": []}, "no system"), ({"roots": ["/dev/sda1", "/dev/sda2"]}, "more than one"), ({"distro": "alpine"}, "alpine"),
                           ({"type": "windows"}, "windows"), ({"lvs": ["/dev/vg/root"]}, "LVM"),
                           ({"fs": {**ok.facts["fs"], "/dev/sda2": "crypto_LUKS"}}, "crypto_LUKS"), ({"fs": {**ok.facts["fs"], "/dev/sda2": "ext4"}}, "not in its fstab"),
                           ({"fs": {**ok.facts["fs"], "/dev/sda1": "btrfs"}}, "btrfs"), ({"gpt": "0FC63DAF-8483-4772-8E79-3D69D8477DE4"}, "unknown")):
            with self.subTest(why), self.assertRaises(node.No) as e:
                node.opened(Guest("/", **facts))
            self.assertEqual(e.exception.code, "unclean")
            self.assertIn(why, str(e.exception))


if __name__ == "__main__":
    unittest.main()
