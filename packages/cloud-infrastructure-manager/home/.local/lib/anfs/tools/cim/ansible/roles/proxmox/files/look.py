"""What a node is, against what hosts.yml says it should be: read-only (roles/proxmox).

  python3 - '<want>'    want: {node, fqdn, address (with its prefix), gateway, mac, storage ({mac,
                        address, mtu} or null), disk, install_disk, pool, store, disposable}

Prints {managed, pve, todo: [[key, what]], problems: [...], notes: [...], interfaces, card, disk_was}.
  managed   cim's to change: Debian, or a Proxmox cim made from it (MARK). One made another way (an
            image, its own installer) is left alone
  todo      what apply would do, in order: packages, network, disk, store
  problems  why nothing may be done: only when there is something to do
_CIM_ROOT: another / (the tests').
"""

import glob
import json
import os
import re
import subprocess
import sys

ROOT = os.environ.get("_CIM_ROOT", "")
MARK = "/etc/cim/proxmox"
IFACES = "/etc/network/interfaces"


def read(path):
    try:
        with open(ROOT + path, errors="replace") as f:
            return f.read()
    except OSError:
        return ""


def run(*argv):
    try:
        p = subprocess.run(argv, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=60)
    except (OSError, subprocess.SubprocessError):
        return ""
    return p.stdout.decode(errors="replace") if p.returncode == 0 else ""


def cards():
    """The machine's own cards (not bridges, taps): {mac: name}"""
    out = {}
    for d in sorted(glob.glob(ROOT + "/sys/class/net/*")):
        if os.path.exists(d + "/device"):
            out[read(d[len(ROOT):] + "/address").strip().lower()] = os.path.basename(d)
    return out


def interfaces(want, lan, storage):
    """/etc/network/interfaces as cim writes it"""
    out = """\
# Written by cim (roles/proxmox) from the site's hosts.yml. Proxmox's own changes to it are kept
# as long as these addresses and cards are as they are here.
auto lo
iface lo inet loopback

iface %s inet manual

# The card's own MAC, pinned: a VM's port never changes it, and cim knows the node by it
auto vmbr0
iface vmbr0 inet static
\taddress %s
\tgateway %s
\thwaddress %s
\tbridge-ports %s
\tbridge-stp off
\tbridge-fd 0
""" % (lan, want["address"], want["gateway"], want["mac"], lan)
    if want["storage"]:
        out += """
# The storage network: no gateway
auto %s
iface %s inet static
\taddress %s
\tmtu %s
""" % (storage, storage, want["storage"]["address"], want["storage"]["mtu"])
    return out + "\nsource /etc/network/interfaces.d/*\n"


def stanzas(text):
    """{auto: {names}, <iface>: {option: value}}"""
    out, cur = {"auto": set()}, None
    for line in text.splitlines():
        w = line.split()
        if not w or w[0].startswith("#"):
            continue
        if w[0] == "auto":
            out["auto"].update(w[1:])
        elif w[0] == "iface" and len(w) >= 4:
            cur = out.setdefault(w[1], {})
            cur["method"] = w[3]
        elif w[0] in ("source", "source-directory", "allow-hotplug", "mapping"):
            cur = None
        elif cur is not None:
            cur[w[0].replace("_", "-")] = " ".join(w[1:]).lower()
    return out


def kept(have, wanted):
    """Whether what cim writes is there, whatever is there beside it"""
    have, wanted = stanzas(have), stanzas(wanted)
    if not wanted["auto"] <= have["auto"]:
        return False
    return all(have.get(i, {}).get(k) == v for i, o in wanted.items() if i != "auto" for k, v in o.items())


def addresses():
    """{interface: {mac, addrs}}"""
    try:
        links = json.loads(run("ip", "-j", "-4", "addr", "show") or "[]")
        macs = {l["ifname"]: l.get("address", "").lower() for l in json.loads(run("ip", "-j", "link", "show") or "[]")}
    except ValueError:
        return {}
    return {l["ifname"]: {"mac": macs.get(l["ifname"], ""),
                          "addrs": ["%s/%s" % (a["local"], a["prefixlen"]) for a in l.get("addr_info", [])]}
            for l in links if "ifname" in l}


def disk_state(path):
    """(problem or None, what is on it) of a disk to be taken whole"""
    real = os.path.realpath(ROOT + path)
    if not os.path.exists(ROOT + path):
        return "no disk %s" % path, ""
    try:
        tree = json.loads(run("lsblk", "-J", "-o", "NAME,TYPE,SIZE,FSTYPE,MOUNTPOINTS", real))["blockdevices"]
    except (ValueError, KeyError):
        return "lsblk does not know %s" % path, ""
    if len(tree) != 1 or tree[0].get("type") != "disk":
        return "%s is not a whole disk" % path, ""
    on, used = [], []

    def walk(d, top):
        mounts = [m for m in d.get("mountpoints") or [] if m]
        if mounts:
            used.append("%s is at %s" % (d["name"], ", ".join(mounts)))
        elif not top and d.get("type") != "part":
            used.append("%s (%s) is on it" % (d["name"], d.get("type")))
        if d.get("fstype"):
            on.append(d["fstype"])
        for c in d.get("children") or []:
            walk(c, False)

    walk(tree[0], True)
    names = [d["name"] for d in [tree[0]] + (tree[0].get("children") or [])]
    for line in run("zpool", "status", "-LP").splitlines():
        w = line.split()
        if w and w[0].startswith("/dev/") and os.path.basename(w[0]) in names:
            used.append("%s is in a pool that is imported" % w[0])
    what = "%s, %s" % (tree[0].get("size"), " ".join(sorted(set(on))) or "nothing on it")
    return ("%s is in use: %s" % (path, "; ".join(used)) if used else None), what


def look(want):
    todo, problems, notes = [], [], []
    pve = os.path.exists(ROOT + "/usr/bin/pveversion")
    out = {"managed": not pve or os.path.exists(ROOT + MARK), "pve": pve, "todo": todo, "problems": problems,
           "notes": notes, "interfaces": "", "card": "", "disk_was": ""}
    if not out["managed"]:
        if want["disk"]:
            notes.append("its Proxmox is not one cim made: its guest_disk is left alone")
        return out

    # --- packages: the name, Proxmox's kernel and packages, Debian's kernel gone
    have = set(run("dpkg-query", "-W", "-f", "${db:Status-Status} ${Package}\n").splitlines())
    old = sorted(p.split()[1] for p in have if re.match(r"installed (linux-image-|os-prober$)", p))
    named = any(l.split()[:1] == [want["address"].split("/")[0]] and want["node"] in l.split()[1:]
                for l in read("/etc/hosts").splitlines()) \
        and not re.search(r"(?m)^127\.\S+\s.*\b%s\b" % re.escape(want["node"]), read("/etc/hosts"))
    kernel = run("uname", "-r").strip()
    if not (pve and "installed proxmox-ve" in have):
        todo.append(["packages", "Debian becomes Proxmox VE: its repository without a subscription, its kernel, its packages; "
                                 "Debian's kernel removed; a reboot"])
    elif old or not named or not kernel.endswith("-pve"):
        todo.append(["packages", "Proxmox VE finished: %s" % "; ".join(
            (["%s removed" % " ".join(old)] if old else []) + ([] if named else ["its name in /etc/hosts"])
            + ([] if kernel.endswith("-pve") else ["it reboots into Proxmox's kernel (it runs %s)" % kernel]))])

    # --- network
    here, mine = cards(), addresses()
    lan = here.get(want["mac"])
    storage = here.get(want["storage"]["mac"]) if want["storage"] else None
    if not lan:
        problems.append("no card with its mac_address %s (it has %s)" % (want["mac"], ", ".join(here) or "none"))
    if want["storage"] and not storage:
        problems.append("no card with its storage_mac %s (it has %s): plug it in, or leave storage_mac out for one link"
                        % (want["storage"]["mac"], ", ".join(here) or "none"))
    if storage and storage == lan:
        problems.append("its storage_mac is its mac_address: two links are two cards")
    if lan and not any(want["address"] in mine.get(i, {}).get("addrs", []) for i in (lan, "vmbr0")):
        problems.append("%s is not on its card %s: it has to be at its target_ip first" % (want["address"], lan))
    if lan and (storage or not want["storage"]):
        out["interfaces"], out["card"] = interfaces(want, lan, storage), lan
        br, st = mine.get("vmbr0", {}), mine.get(storage, {})
        live = want["address"] in br.get("addrs", []) and br.get("mac") == want["mac"] \
            and os.path.exists(ROOT + "/sys/class/net/vmbr0/brif/" + lan) \
            and (not storage or want["storage"]["address"] in st.get("addrs", []))
        if os.path.exists(ROOT + IFACES + ".cim-old") or not live or not kept(read(IFACES), out["interfaces"]):
            todo.append(["network", "vmbr0 over %s, %s, its MAC pinned%s; a reboot; the old network is back by itself if cim "
                                    "does not reach it" % (lan, want["address"], "; %s on %s, the storage network"
                                                           % (want["storage"]["address"], storage) if storage else "")])

    # --- the VMs' disk
    pools = dict(l.split("\t")[:2] for l in run("zpool", "list", "-H", "-o", "name,health").splitlines() if "\t" in l)
    if want["disk"]:
        if not want["disk"].startswith("/dev/disk/by-id/"):
            problems.append("guest_disk %s: a disk is named by /dev/disk/by-id/, which stays the same" % want["disk"])
        elif want["install_disk"] and os.path.realpath(ROOT + want["disk"]) == os.path.realpath(ROOT + want["install_disk"]):
            problems.append("guest_disk %s is its install_disk" % want["disk"])
        elif want["pool"] in pools:
            real = os.path.realpath(ROOT + want["disk"])
            on = [os.path.basename(w) for w in re.findall(r"/dev/\S+", run("zpool", "status", "-LP", want["pool"]))]
            if not any(re.fullmatch(re.escape(os.path.basename(real)) + r"(p?\d+)?", o) for o in on):
                problems.append("its pool %s is on %s, not on its guest_disk %s" % (want["pool"], ", ".join(on), want["disk"]))
            if pools[want["pool"]] != "ONLINE":
                notes.append("the pool %s is %s" % (want["pool"], pools[want["pool"]]))
        else:
            bad, out["disk_was"] = disk_state(want["disk"])
            if bad:
                problems.append(bad)
            else:
                todo.append(["disk", "%s IS ERASED, ALL OF IT (%s): the pool %s, for the VMs"
                             % (want["disk"], out["disk_was"], want["pool"])])
        store = re.search(r"(?m)^(\S+): %s$((?:\n[ \t].*)*)" % re.escape(want["store"]), read("/etc/pve/storage.cfg"))
        if not store:
            todo.append(["store", "Proxmox's storage %s, on the pool %s" % (want["store"], want["pool"])])
        elif store.group(1) != "zfspool" or not re.search(r"(?m)^\s+pool %s$" % re.escape(want["pool"]), store.group(2)):
            problems.append("Proxmox's storage %s is there, and is not the pool %s" % (want["store"], want["pool"]))

    # --- whether it may be changed
    if any(read(p).strip() for p in ("/etc/pve/corosync.conf", "/etc/corosync/corosync.conf")):
        problems.append("it is in a cluster: a member is not changed")
    if not want["disposable"]:
        problems.append("it is not marked disposable: true in hosts.yml")
    if not pve:
        rel = dict(l.split("=", 1) for l in read("/etc/os-release").splitlines() if "=" in l)
        if rel.get("ID") != "debian" or rel.get("VERSION_CODENAME") != "trixie" or run("uname", "-m").strip() != "x86_64":
            problems.append("only Debian 13 (trixie) on x86-64 becomes Proxmox in place")
        if read("/etc/hostname").strip().split(".")[0] != want["node"]:
            problems.append("its name is %s: Proxmox keeps the one it is installed with" % (read("/etc/hostname").strip() or "none"))
    if not todo:
        del problems[:]
    return out


if __name__ == "__main__":
    print(json.dumps(look(json.loads(sys.argv[1]))))
