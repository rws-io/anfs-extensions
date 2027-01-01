"""A tenant's VM saved as a disk image on the site's NAS, or such an image removed: what a Proxmox node
runs, as root, for cim cluster image create and remove (sh/image.sh sends it on stdin, SRC here). The
standard library, and python3-guestfs for the cleaning (the cluster role's tenants_node.yml installs it).

  where <vmid> <owner>                      the node that the owner's VM is on, asked of any
  create <vmid> <owner> <name> <storage>    the VM's disk, cleaned, as <storage>:import/ctm.<owner>.<name>.qcow2
  remove <owner> <name> <storage>           that file away
  clean <device>                            (create runs it, in a unit of its own)

One line of JSON on stdout, {"ok": true, ..} or {"ok": false, "code": .., "why": ..}. Progress goes nowhere.

Of its caller it takes a VM's ID and names, each of a strict form; the disk, its path and the directory
are Proxmox's to say. The VM has to be in the pool ctm/<owner>: another is refused, and not told from
one that is not there. An owner's images are ctm.<owner>.<name>.qcow2 and no other file is ever
written or removed: no name has a dot, so none of the site's own can be meant.

CREATE  The VM is shut down by its power button, its disk's snapshot taken (ZFS, an instant), and it is
started again: what follows is a copy's. A clone of the snapshot is cleaned, written to the NAS under a
temporary name, looked at, and given its name with a link, which never takes the place of a file. At
the end, however it ends, the clone, the snapshot and the temporary file are gone and the VM runs if it
did. What a run that was killed left is removed by the next one on the node.

A GUEST'S DISK IS HOSTILE. Its file systems are never mounted here, nor read by this kernel (the clone
has no partitions here: volmode=dev). libguestfs opens them inside a small VM of its own, its
appliance, with no network, in a unit with a user of its own that may open that one disk and no other, and
with limits on memory, processor and time. A link in the guest leads nowhere but into the guest.

CLEAN  Everything it removes is in clean(). A disk that it cannot read whole is refused, never saved as it
is: encrypted, LVM, another system than Debian, a file system that its fstab does not name or that
keeps what was deleted.
"""
import contextlib
import fcntl
import json
import os
import re
import resource
import shutil
import signal
import subprocess
import sys
import time

NAME = r"[a-z](?:[a-z0-9-]{0,18}[a-z0-9])?"
ID = r"[1-9][0-9]{2,8}"
IMAGE = r"[a-z](?:[a-z0-9-]{0,38}[a-z0-9])?"
STORAGE = r"[A-Za-z][A-Za-z0-9_.-]{0,63}"
MARK = "cim-image"            # the snapshot's name, and how the clone's begins
DOWN = 90                     # seconds a guest has to shut down
CLEAN = 600                   # seconds the cleaning may take
WRITE = 3600                  # and the writing
MEMORY = 512                  # MiB of the appliance
SRC = globals().get("SRC", "")  # this file's text, when it came on stdin (SEND)
SEND = "import sys; s = sys.stdin.read(); exec(compile(s, 'image-node', 'exec'), {'__name__': '__main__', 'SRC': s})"
ROOM = 1 << 30                # bytes that stay free, on the NAS and on the node
SYSTEMS = ("debian",)
FILES = ("ext2", "ext3", "ext4", "vfat", "xfs", "swap")   # whose free space can be given back whole
LOCK = os.environ.get("_CIM_IMAGE_LOCK", "/run/lock/cim-image")
ZVOLS = os.environ.get("_CIM_IMAGE_ZVOLS", "/dev/zvol")   # udev's link to each volume's device
TICK = float(os.environ.get("_CIM_IMAGE_TICK", "1"))   # a second, shorter in the tests


class No(Exception):
    """Refused, or failed: a word for a program, and a person's words."""

    def __init__(self, code, why):
        super().__init__(why)
        self.code = code


class Stopped(No):
    """By a signal."""


def run(*argv, wait=120, **more):
    """A command's output; No with the last line of what it said when it fails."""
    more = more if "input" in more else {"stdin": subprocess.DEVNULL, **more}
    try:
        r = subprocess.run(argv, capture_output=True, text=True, timeout=wait, errors="replace", **more)
    except subprocess.TimeoutExpired:
        raise No("failed", f"{argv[0]} did not end in {wait} s") from None
    if r.returncode:
        raise No("failed", f"{' '.join(argv[:2])}: {last(r.stderr) or last(r.stdout) or r.returncode}")
    return r.stdout


def last(text):
    """The last line of what a command said, short and plain: a guest may have had a part in it."""
    lines = [x for x in text.splitlines() if x.strip()]
    return re.sub(r"[^ -~]", "?", lines[-1])[:300] if lines else ""


def pvesh(path, **params):
    return json.loads(run("pvesh", "get", path, *(x for k, v in params.items() for x in (f"--{k}", str(v))), "--output-format", "json"))


def form(what, pattern, v):
    if not re.fullmatch(pattern, v):
        raise No("invalid", f"that is not {what}")
    return v


# --- What is where ----------------------------------------------------------------------------------

def directory(storage):
    """Where the storage's images for import are, on this node."""
    s = pvesh(f"/storage/{storage}")
    if "import" not in str(s.get("content", "")).split(",") or not s.get("path"):
        raise No("unavailable", f"storage {storage} holds no images for import")
    if not int(pvesh(f"/nodes/localhost/storage/{storage}/status").get("active") or 0):
        raise No("unavailable", f"storage {storage} is not active on this node")
    d = os.path.join(s["path"], "import")
    if not os.path.isdir(d):
        raise No("unavailable", f"storage {storage} has no directory for images")
    return d


def where(vmid, owner):
    """The node that the VM is on: it is in the owner's pool, or No, which does not say whose it is instead."""
    form("a VM's ID", ID, vmid)
    form("an owner's name", NAME, owner)
    try:
        members = (pvesh("/pools", poolid=f"ctm/{owner}") or [{}])[0].get("members") or []
    except No:
        members = []
    for m in members:
        if m.get("vmid") == int(vmid) and m.get("type") == "qemu":
            return {"node": m["node"]}
    raise No("unknown", f"{owner} has no VM {vmid}")


def guest(vmid, owner):
    """The VM's disk's ZFS volume, its size and what is in it, in bytes. The VM is the owner's and on this node, or No."""
    if where(vmid, owner)["node"] != here():
        raise No("busy", f"VM {vmid} is not on this node any more")
    c = pvesh(f"/nodes/localhost/qemu/{vmid}/config")
    if c.get("lock") or c.get("template"):
        raise No("busy", f"something else is being done with the VM ({c.get('lock') or 'template'})")
    disks = {k: v for k, v in c.items() if re.fullmatch(r"(virtio|scsi|sata|ide|efidisk|tpmstate)[0-9]+", k) and "media=cdrom" not in str(v)}
    if list(disks) != ["virtio0"]:
        raise No("refused", "the VM has other disks than the one it was made with")
    volume = disks["virtio0"].split(",")[0].removeprefix("file=")
    m = re.fullmatch(rf"({STORAGE}):(vm-{vmid}-disk-[0-9]+)", volume)
    if not m:
        raise No("refused", "the VM's disk is not its own")
    s = pvesh(f"/storage/{m[1]}")
    if s.get("type") != "zfspool":
        raise No("refused", f"storage {m[1]} is no ZFS pool: only there is a disk's copy made")
    zvol = f"{s['pool']}/{m[2]}"
    return zvol, int(zfs(zvol, "volsize")), int(zfs(zvol, "logicalreferenced"))


def here():
    """This node, as Proxmox names it."""
    return run("hostname", "-s").strip()


def zfs(dataset, key):
    return run("zfs", "get", "-Hpo", "value", key, dataset).strip()


def status(vmid):
    return pvesh(f"/nodes/localhost/qemu/{vmid}/status/current").get("status")


# --- Create -----------------------------------------------------------------------------------------

def leftovers(parent, d):
    """What a run that was killed on this node has left: this one holds the node's lock, so nobody has it now."""
    subprocess.run(["systemctl", "stop", f"{MARK}.service"], capture_output=True)
    for line in run("zfs", "list", "-Hro", "name", "-t", "filesystem,volume", "-d", "1", parent).splitlines():
        if re.fullmatch(rf"{re.escape(parent)}/{MARK}-[0-9]+", line):
            run("zfs", "destroy", line)
    for line in run("zfs", "list", "-Hro", "name", "-t", "snapshot", parent).splitlines():
        if re.fullmatch(rf"{re.escape(parent)}/vm-[0-9]+-disk-[0-9]+@{MARK}", line):
            run("zfs", "destroy", line)
    for f in os.listdir(d):
        if f.startswith(f".{MARK}.{here()}."):
            os.unlink(os.path.join(d, f))


@contextlib.contextmanager
def node_lock():
    """One at a time on a node: the appliance and the writing are a load beside its VMs."""
    with open(LOCK, "w") as f:
        try:
            fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise No("locked", "another image is being made on this node") from None
        yield


def create(vmid, owner, name, storage):
    form("a VM's ID", ID, vmid)
    form("an owner's name", NAME, owner)
    form("an image's name", IMAGE, name)
    form("a storage's name", STORAGE, storage)
    with node_lock():
        d = directory(storage)
        zvol, size, used = guest(vmid, owner)
        final = os.path.join(d, f"ctm.{owner}.{name}.qcow2")
        part = os.path.join(d, f".{MARK}.{here()}.{owner}.{name}.part")
        parent = zvol.rsplit("/", 1)[0]
        leftovers(parent, d)
        if os.path.lexists(final):
            raise No("taken", f"{owner} has an image {name} already")
        # compressed it is a part of this; what is there is not known before
        if shutil.disk_usage(d).free < used + ROOM:
            raise No("exhausted", f"storage {storage} has no room for it: up to {used >> 20} MiB, and {ROOM >> 20} stay free")
        if int(zfs(parent, "available")) < ROOM:
            raise No("exhausted", "the node's disks are full")
        snapshot, clone, took = f"{zvol}@{MARK}", f"{parent}/{MARK}-{vmid}", {}
        try:
            began = time.monotonic()
            still(vmid, lambda: run("zfs", "snapshot", snapshot))
            took["down"] = time.monotonic() - began
            # no partitions of a guest's for this kernel to look into
            run("zfs", "clone", "-o", "volmode=dev", snapshot, clone)
            device = volume(clone)
            began = time.monotonic()
            system = cleaned(device)
            took["clean"] = time.monotonic() - began
            began = time.monotonic()
            written(device, part, size)
            took["write"] = time.monotonic() - began
            try:
                os.link(part, final)
            except FileExistsError:
                # NFS says so too when it did it and its answer was lost
                if os.stat(part).st_ino != os.lstat(final).st_ino:
                    raise No("taken", f"{owner} has an image {name} already") from None
            return {"name": name, "owner": owner, "disk": size, "size": os.stat(final).st_size, "system": system,
                    "seconds": {k: round(v, 1) for k, v in took.items()}}
        finally:
            with contextlib.suppress(FileNotFoundError):
                os.unlink(part)
            for what in (clone, snapshot):
                away(what)


def volume(clone):
    """A new volume's device. ZFS makes it after `zfs clone` has ended, so udev may have nothing to settle yet:
    its link, which udev makes last, is waited for."""
    link = f"{ZVOLS}/{clone}"
    for _ in range(60):
        run("udevadm", "settle", wait=60)
        if os.path.islink(link):
            return os.path.realpath(link)
        time.sleep(TICK / 2)
    raise No("failed", "the node did not make the device of the copy, 30 s after it was asked for")


def away(what):
    """A clone or a snapshot destroyed, when it is there. udev may hold a new volume for a moment."""
    for left in range(10, -1, -1):
        if subprocess.run(["zfs", "list", "-t", "all", what], capture_output=True).returncode:
            return
        r = subprocess.run(["zfs", "destroy", what], capture_output=True, text=True)
        if r.returncode == 0:
            return
        if left:
            time.sleep(TICK)
    print(f"{what} is left: {last(r.stderr)}; the next run on this node removes it", file=sys.stderr)


def still(vmid, do):
    """Done while the VM is off. It runs again after that if it did before, whatever happened: being stopped
    waits until it does."""
    HELD.append(None)
    try:
        return off(vmid, do)
    finally:
        HELD.pop(0)
        if HELD:
            HELD.clear()
            stop()


def off(vmid, do):
    was = status(vmid)
    if was not in ("running", "stopped"):
        raise No("refused", f"the VM's status is {was}")
    if was == "stopped":
        return do()
    try:
        run("qm", "shutdown", vmid, "--timeout", str(DOWN), wait=DOWN + 30)
    except No as e:
        if status(vmid) == "running":
            raise No("unresponsive", f"the VM did not react to its power button in {DOWN} seconds: it runs, and may still go down") from e
    try:
        # one that HA has is shut down by it, a little later
        if not comes(vmid, "stopped", DOWN):
            raise No("unresponsive", "the VM is not shut down")
        do()
    finally:
        up(vmid)


def comes(vmid, want, seconds):
    for left in range(seconds, -1, -1):
        if status(vmid) == want:
            return True
        if left:
            time.sleep(TICK)
    return False


def up(vmid):
    """The VM started, and it runs; HA takes its time."""
    why = "it does not run a minute later"
    for _ in range(3):
        if status(vmid) == "running":
            return
        try:
            run("qm", "start", vmid)
            if comes(vmid, "running", 60):
                return
        except No as e:
            why = str(e)
            time.sleep(3 * TICK)
    raise No("down", f"the VM was shut down and does not start again: {why}")


def cleaned(device):
    """clean(), in a unit: a user that is nobody else, one disk, no network, and an end. Its name is one, so
    its user is too, whose appliance is kept."""
    unit = f"{MARK}.service"
    argv = ["systemd-run", "--quiet", "--pipe", "--wait", "--collect", f"--unit={unit}", "--service-type=exec"]
    for p in ("DynamicUser=yes", f"User={MARK}", "SupplementaryGroups=disk kvm", "DevicePolicy=closed", f"DeviceAllow={device} rw", "DeviceAllow=/dev/kvm rw",
              "PrivateNetwork=yes", "RestrictAddressFamilies=AF_UNIX AF_NETLINK", "PrivateTmp=yes", "ProtectHome=yes", "ProtectSystem=strict",
              "ProtectProc=invisible", "ProtectKernelTunables=yes", "ProtectControlGroups=yes", "RestrictSUIDSGID=yes", "CapabilityBoundingSet=",
              f"CacheDirectory={MARK}", "CacheDirectoryMode=0700", f"MemoryMax={MEMORY * 2 + 512}M", "MemorySwapMax=0",
              "CPUQuota=200%", "CPUWeight=20", "IOWeight=20", "TasksMax=200", "LimitCORE=0", f"RuntimeMaxSec={CLEAN}",
              "Environment=LIBGUESTFS_BACKEND=direct", f"Environment=LIBGUESTFS_CACHEDIR=/var/cache/{MARK}", "Environment=HOME=/tmp"):
        argv += ["-p", p]
    try:
        out = run(*argv, sys.executable, "-I", "-c", SEND, "clean", device, wait=CLEAN + 60, input=SRC)
    except Stopped:
        raise
    except No as e:
        raise No("failed", f"the cleaning did not end by itself (it has {CLEAN} seconds, and {MEMORY} MiB): {e}") from None
    finally:
        # stopped in the middle, it would go on without this one, and hold the clone
        subprocess.run(["systemctl", "stop", unit], capture_output=True)
    try:
        said = json.loads(out[-4096:].splitlines()[-1])
        ok, system, code, why = said["ok"] is True, str(said.get("system")), str(said.get("code")), str(said.get("why"))
    except (ValueError, IndexError, KeyError, TypeError, AttributeError):
        raise No("failed", "the cleaning did not say how it ended") from None
    if not ok:
        raise No("unclean" if code == "unclean" else "failed", last(why))
    return last(system)


def written(device, part, size):
    """The disk as a compressed qcow2, whole in itself: no other file behind it."""
    def limits():
        # a disk that does not compress is a little larger than itself
        most = size + size // 50 + (64 << 20)
        resource.setrlimit(resource.RLIMIT_FSIZE, (most, most))
        os.nice(10)
    run("qemu-img", "convert", "-q", "-f", "raw", "-O", "qcow2", "-c", "-o", "compression_type=zstd", "-m", "2", device, part,
        wait=WRITE, preexec_fn=limits)
    i = json.loads(run("qemu-img", "info", "-f", "qcow2", "--output=json", part))
    more = (i.get("format-specific") or {}).get("data") or {}
    if i.get("format") != "qcow2" or i.get("virtual-size") != size or any(k.startswith(("backing", "full-backing")) for k in i) \
            or any(k.startswith("data-file") for k in more) or i.get("encrypted"):
        raise No("failed", "the image that was written is not what was asked for")
    with open(part, "rb+") as f:
        os.fsync(f.fileno())
    os.chmod(part, 0o644)


def remove(owner, name, storage):
    form("an owner's name", NAME, owner)
    form("an image's name", IMAGE, name)
    form("a storage's name", STORAGE, storage)
    f = os.path.join(directory(storage), f"ctm.{owner}.{name}.qcow2")
    try:
        size = os.lstat(f).st_size
        os.unlink(f)
    except FileNotFoundError:
        raise No("unknown", f"{owner} has no image {name}") from None
    return {"name": name, "owner": owner, "size": size}


# --- Clean ------------------------------------------------------------------------------------------

def unclean(why):
    return No("unclean", why)


def opened(g):
    """The guest's system found and mounted in the appliance, every file system of it; its name."""
    roots = list(g.inspect_os())
    if len(roots) != 1:
        raise unclean("no system is found on its disk (an encrypted one is not read)" if not roots else "there is more than one system on its disk")
    root = roots[0]
    if g.lvs():
        raise unclean("its disk is LVM's")
    kind, distro = g.inspect_get_type(root), g.inspect_get_distro(root)
    if kind != "linux" or distro not in SYSTEMS:
        raise unclean(f"its system is {distro if kind == 'linux' else kind}: an image is made of Debian alone")
    at = sorted(dict(g.inspect_get_mountpoints(root)).items(), key=lambda m: len(m[0]))
    for point, device in at:
        g.mount(device, point)
    mounted = {g.canonical_device_name(device) for _, device in at}
    for device, fs in dict(g.list_filesystems()).items():
        if g.canonical_device_name(device) in mounted or fs == "swap":
            if fs not in FILES:
                raise unclean(f"{device} is {fs}: what was deleted from it may still be there")
            continue
        # what has no file system: the BIOS boot partition
        if fs == "unknown" and g.part_get_gpt_type(g.part_to_dev(device), g.part_to_partnum(device)).upper() == "21686148-6449-6E6F-744E-656564454649":
            continue
        raise unclean(f"{device} ({fs}) is not in its fstab: what is on it cannot be cleaned")
    return f"{distro} {g.inspect_get_major_version(root)}.{g.inspect_get_minor_version(root)}"


def clean(g):
    """What is not to go into an image, each by what it is. g: libguestfs, the guest's root mounted."""
    def gone(*patterns):
        for p in patterns:
            for f in g.glob_expand_opts(p, directoryslash=False):
                g.rm_rf(f)

    def emptied(d):
        # a link may lead to it, within the guest
        if g.is_dir(d, followsymlinks=True):
            for f in g.ls(d):
                g.rm_rf(f"{d}/{f}")

    def lines(f):
        return g.read_file(f).decode("utf-8", "surrogateescape").split("\n") if g.is_file(f, followsymlinks=True) else []

    def put(f, text, mode):
        g.write(f, text.encode("utf-8", "surrogateescape"))
        g.chmod(mode, f)

    people = [x.split(":") for x in lines("/etc/passwd") if x.count(":") == 6]
    homes = sorted({os.path.normpath(p[5]) for p in people if p[5].startswith("/")} | {"/root"} | {f"/home/{d}" for d in (g.ls("/home") if g.is_dir("/home") else [])})

    # who it is: a host's keys and ids, which its first boot makes again
    gone("/etc/ssh/ssh_host_*", "/var/lib/dbus/machine-id", "/etc/machine-id")
    put("/etc/machine-id", "", 0o444)
    gone("/var/lib/systemd/random-seed", "/var/lib/systemd/credential.secret")
    g.rm_rf("/etc/hostname")
    put("/etc/hostname", "localhost\n", 0o644)
    # what cloud-init did, so that it does it again; the network it wrote
    emptied("/var/lib/cloud")
    gone("/etc/netplan/50-cloud-init.yaml", "/etc/network/interfaces.d/50-cloud-init", "/etc/systemd/network/10-cloud-init-*",
         "/etc/ssh/sshd_config.d/50-cloud-init.conf", "/etc/udev/rules.d/70-persistent-net.rules", "/etc/sudoers.d/90-cloud-init-users")
    for d in ("/var/lib/dhcp", "/var/lib/dhcpcd", "/var/lib/NetworkManager"):
        emptied(d)
    # who gets in: every user's keys, both ways, and passwords. Nobody can, until cloud-init lets its own in
    for h in homes:
        h = h.rstrip("/")
        g.rm_rf(f"{h}/.ssh")
        # a pattern of a name that the guest gave would be its own
        if not re.search(r"[*?\[\]{}\\]", h):
            gone(f"{h}/.*history", f"{h}/.lesshst", f"{h}/.viminfo", f"{h}/.wget-hsts")
    for f, mode in (("/etc/shadow", 0o640), ("/etc/passwd", 0o644), ("/etc/gshadow", 0o640)):
        rows = [x.split(":") for x in lines(f)]
        for r in rows:
            if len(r) > 1 and not (r[1].startswith(("!", "*")) or f == "/etc/passwd" and r[1] == "x"):
                r[1] = "!"
        if rows:
            put(f, "\n".join(":".join(r) for r in rows), mode)
    gone("/etc/shadow-", "/etc/gshadow-", "/etc/passwd-", "/etc/group-")
    # what it did
    emptied("/var/log/journal")
    gone("/var/log/*.gz", "/var/log/*.[0-9]", "/var/log/*/*.gz", "/var/log/*/*.[0-9]", "/var/log/cloud-init*")
    logs = g.realpath("/var/log") if g.is_dir("/var/log", followsymlinks=True) else ""
    for f in g.find(logs) if logs else []:
        if g.is_file(f"{logs}/{f}"):
            g.truncate(f"{logs}/{f}")
    for d in ("/tmp", "/var/tmp", "/var/lib/systemd/coredump", "/var/crash", "/var/spool/mail", "/var/mail"):
        emptied(d)
    # memory that was written out
    for x in lines("/etc/fstab"):
        f = (x.split() + ["", "", ""])[:3]
        if f[2] == "swap" and f[0].startswith("/") and not f[0].startswith("/dev/") and g.is_file(f[0]):
            size = g.filesize(f[0])
            g.rm(f[0])
            g.fill(0, size, f[0])
            g.chmod(0o600, f[0])
            g.mkswap_file(f[0])
    for device, fs in dict(g.list_filesystems()).items():
        if fs == "swap":
            uuid = g.vfs_uuid(device)
            g.zero_device(device)
            g.mkswap(device, **({"uuid": uuid} if uuid else {}))


def appliance(device):
    """A guest's disk cleaned, in libguestfs's VM. Its system's name."""
    import guestfs
    g = guestfs.GuestFS(python_return_dict=True)
    try:
        g.set_network(False)
        g.set_memsize(MEMORY)
        g.set_smp(1)
        g.add_drive_opts(device, format="raw", readonly=False, discard="enable")
        g.launch()
        try:
            system = opened(g)
        except RuntimeError as e:
            raise unclean(f"its disk does not read: {e}") from None
        clean(g)
        # what was deleted is not in the image either: given back whole blocks at a time, then the rest written over
        mounted = {d: g.vfs_type(d) for d in g.mountpoints()}
        for device, at in g.mountpoints().items():
            g.fstrim(at)
            if not mounted[device].startswith("ext"):
                g.zero_free_space(at)
        g.umount_all()
        for device, fs in mounted.items():
            if fs.startswith("ext"):
                g.zerofree(device)
        g.shutdown()
    except RuntimeError as e:
        raise No("failed", f"the cleaning stopped: {e}") from None
    finally:
        g.close()
    return system


# --------------------------------------------------------------------------------------------------

HELD = []                     # still() is at work; more than one, and it was asked to stop


def stop(*_):
    if HELD:
        HELD.append(None)
        return
    # once: what puts things back is not to be stopped as well
    for s in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT):
        signal.signal(s, signal.SIG_IGN)
    raise Stopped("failed", "it was stopped")


def main(what, *args):
    for s in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT):
        signal.signal(s, stop)
    try:
        out = {"ok": True, **({"system": appliance(*args)} if what == "clean" else {"where": where, "create": create, "remove": remove}[what](*args))}
    except No as e:
        out = {"ok": False, "code": e.code, "why": str(e)}
    except (OSError, ValueError, KeyError, TypeError) as e:
        out = {"ok": False, "code": "failed", "why": f"{type(e).__name__}: {last(str(e))}"}
    with contextlib.suppress(BrokenPipeError):
        print(json.dumps(out), flush=True)


if __name__ == "__main__":
    main(*sys.argv[1:])
