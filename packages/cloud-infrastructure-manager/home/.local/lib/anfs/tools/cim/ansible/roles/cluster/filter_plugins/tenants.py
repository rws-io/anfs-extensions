"""The cluster role's tenants filters: what cluster.yml's tenants: asks of the cluster, against
what it has. Plain Python, no Ansible import, so cim's tests run it on its own.

  cluster_tenants_plan(declared, zones, running, pools)
      declared  cluster_declared.tenants: {zone, range, mtu, peers: {member: address}, storage, images}
      zones     pvesh get /cluster/sdn/zones (the configuration)
      running   the same with --running 1 (what the last apply of SDN put on the nodes)
      pools     pvesh get /pools
      Returns {lines: [[sign, what]], notes, differs (another zone of that name: cim leaves it),
      problems (verify: every line), zone: [[argv]...], apply (SDN is to be applied), pool: [[argv]...]}
  cluster_ctm_account(declared)   ctm's account, as the apitoken filter takes one
  cluster_tenants_vnets(range)    the tenants' VNets on a node, as nftables matches a name: ctm
      names one t<the range's second octet><tenant, 3 digits><n> (t430011 of 10.43.0.0/16): t43*
  cluster_vnets_bare(vnets, zone, range)   the zone's VNets (pvesh get /cluster/sdn/vnets) of another
      name: the rule below does not hold on them
  cluster_vxlan_rules(peers, vnets)   the node's nftables, two tables of one name: inet, VXLAN from
      the other nodes alone; bridge, nothing from a tenant's VNet to the node, nor routed by it
  cluster_vxlan_ok(nft_json, peers)   whether the inet table loaded (nft -j list table) is that one
  cluster_fence_ok(nft_json, vnets)   the same of the bridge table

ctm's rights (upstream, read 2026-12-30: pve-access-control's RPCEnvironment.pm, pve-network's and
qemu-server's API modules), a role per kind of thing, each on its own path and nowhere else:

  ctm-vms      /pool/ctm (propagated: a pool per tenant below it, ctm/<tenant>): make, configure,
               start, delete and read the VMs in it, and open their consoles (VM.Console: ctm
               instance terminal). A VM outside the pool is not one of its: it has nothing on /vms
               or on /, so cim's VMs are refused and not listed.
  ctm-sdn      /sdn/zones/<zone> (propagated: its VNets): make VNets and subnets (SDN.Allocate),
               read them, put a NIC on one (SDN.Use). And /sdn, NOT propagated: applying SDN
               (PUT /cluster/sdn) is checked there and nowhere narrower; not propagated, it gives
               nothing on another zone (making one is checked on /sdn/zones).
  ctm-storage  /storage/<storage>: Datastore.AllocateSpace, its VMs' disks.
  ctm-images   /storage/<images>: Datastore.Audit, enough to import from (check_volume_access).

No User.*, no Sys.*, no Permissions.Modify, no Datastore.Allocate (snippets, other guests' disks).
"""

MARK = "cim"
POOL = "ctm"
CTM = "ctm@pve"
VXLAN_PORT = 4789
TABLE = "cim_vxlan"

VMS = ["Pool.Allocate", "Pool.Audit", "VM.Allocate", "VM.Audit", "VM.Config.CDROM", "VM.Config.CPU",
       "VM.Config.Cloudinit", "VM.Config.Disk", "VM.Config.HWType", "VM.Config.Memory",
       "VM.Config.Network", "VM.Config.Options", "VM.Console", "VM.GuestAgent.Audit", "VM.PowerMgmt"]
SDN = ["SDN.Allocate", "SDN.Audit", "SDN.Use"]


def _list(v):
    if isinstance(v, dict):
        v = list(v)
    if isinstance(v, str):
        v = v.replace(";", ",").replace(" ", ",").split(",")
    return sorted(str(x).strip() for x in v or [] if str(x).strip())


def _zone_diff(z, want_mtu, want_peers):
    """What is not as declared in a zone of the right type: [what...]."""
    out = []
    if _list(z.get("peers")) != want_peers:
        out.append(f"peers {', '.join(_list(z.get('peers'))) or 'none'} -> {', '.join(want_peers)}")
    if str(z.get("mtu") or "") != str(want_mtu):
        out.append(f"mtu {z.get('mtu') or 'unset'} -> {want_mtu}")
    if _list(z.get("nodes")):
        out.append(f"on {', '.join(_list(z.get('nodes')))} alone -> every node")
    if str(z.get("vxlan-port") or VXLAN_PORT) != str(VXLAN_PORT):
        out.append(f"port {z.get('vxlan-port')} -> {VXLAN_PORT}")
    return out


def cluster_tenants_plan(declared, zones, running, pools):
    zone, mtu = declared["zone"], int(declared["mtu"])
    peers = sorted(declared["peers"].values())
    lines, notes, differs, argv, pool = [], [], [], [], []
    have = next((z for z in zones or [] if z.get("zone") == zone), None)
    runs = next((z for z in running or [] if z.get("zone") == zone), None)
    if have is None:
        lines.append(["+", f"sdn zone {zone}: vxlan over {', '.join(sorted(declared['peers']))}, mtu {mtu}"])
        argv.append(["pvesh", "create", "/cluster/sdn/zones", "--type", "vxlan", "--zone", zone,
                     "--peers", ",".join(peers), "--mtu", str(mtu)])
    elif have.get("type") != "vxlan":
        differs.append(f"sdn zone {zone} is of type {have.get('type')}, not vxlan: cim leaves it "
                       f"(another tenants.zone in cluster.yml, or remove it by hand)")
        lines.append(["~", differs[0]])
    else:
        diff = _zone_diff(have, mtu, peers)
        if diff:
            lines.append(["~", f"sdn zone {zone}: {'; '.join(diff)}"])
            cmd = ["pvesh", "set", f"/cluster/sdn/zones/{zone}", "--peers", ",".join(peers), "--mtu", str(mtu)]
            gone = [k for k in ("nodes", "vxlan-port") if have.get(k)]
            argv.append(cmd + (["--delete", ",".join(gone)] if gone else []))
        elif runs is None or runs.get("type") != "vxlan" or _zone_diff(runs, mtu, peers):
            lines.append(["~", f"sdn zone {zone}: declared, not applied on the nodes (pvesh set /cluster/sdn)"])
    if not any(p.get("poolid") == POOL for p in pools or []):
        lines.append(["+", f"pool {POOL}: ctm's VMs (a pool per tenant below it)"])
        pool.append(["pvesh", "create", "/pools", "--poolid", POOL, "--comment", MARK])
    apply = not differs and any("sdn zone" in w for _, w in lines)
    if apply:
        notes.append("applying SDN applies whatever else is pending in it, on every node (Proxmox has one apply for all of SDN)")
    return {"lines": lines, "notes": notes, "differs": differs, "problems": [w for _, w in lines],
            "zone": argv, "apply": apply, "pool": pool}


def cluster_ctm_account(declared):
    grants = [
        {"path": f"/pool/{POOL}", "role": "ctm-vms", "privs": VMS, "propagate": 1},
        {"path": f"/sdn/zones/{declared['zone']}", "role": "ctm-sdn", "privs": SDN, "propagate": 1},
        {"path": "/sdn", "role": "ctm-sdn", "privs": SDN, "propagate": 0},
        {"path": f"/storage/{declared['storage']}", "role": "ctm-storage", "privs": ["Datastore.AllocateSpace"], "propagate": 1},
    ]
    if declared.get("images"):
        grants.append({"path": f"/storage/{declared['images']}", "role": "ctm-images", "privs": ["Datastore.Audit"], "propagate": 1})
    # strict: a right it has beside these is taken away
    return {"user": CTM, "token": "ctm", "what": "the tenant operator's", "strict": True, "grants": grants}


def cluster_tenants_vnets(cidr):
    return f"t{int(str(cidr).split('.')[1])}*"


def cluster_vnets_bare(vnets, zone, cidr):
    start = cluster_tenants_vnets(cidr)[:-1]
    return sorted(v["vnet"] for v in vnets or [] if v.get("zone") == zone and not v["vnet"].startswith(start))


def cluster_vxlan_rules(peers, vnets):
    addrs = ", ".join(sorted(peers))
    elements = f"\t\telements = {{ {addrs} }}\n" if addrs else ""
    return f"""# cim (the cluster role's tenants_node.yml): VXLAN (UDP {VXLAN_PORT}) is not encrypted, and other
# machines are on the compute network: this node takes it from the cluster's other nodes alone. A
# table of its own, beside Proxmox's firewall: a drop here holds whatever that one accepts.
table inet {TABLE} {{
}}
delete table inet {TABLE}
table inet {TABLE} {{
\tset peers {{
\t\ttype ipv4_addr
{elements}\t}}
\tchain input {{
\t\ttype filter hook input priority -10; policy accept;
\t\tudp dport {VXLAN_PORT} ip saddr @peers return
\t\tudp dport {VXLAN_PORT} counter drop
\t}}
}}
# A tenant's VNet ({vnets}) is a bridge on every node, and the node is on it (its IPv6 link-local
# address, and its others to who asks). This hook has what a bridge hands up to the node itself, for
# it or for it to route, ARP and IPv6 too: none of it is taken. Frames from port to port (VM to VM,
# to the router, over VXLAN) never pass here, bridge netfilter on or not. By name: a VNet made
# after this is loaded is under it.
table bridge {TABLE} {{
}}
delete table bridge {TABLE}
table bridge {TABLE} {{
\tchain input {{
\t\ttype filter hook input priority 0; policy accept;
\t\tmeta ibrname "{vnets}" counter drop
\t}}
}}
"""


def _loaded(nft_json):
    items = (nft_json or {}).get("nftables") or []
    rules = [[e for e in i["rule"].get("expr") or [] if "counter" not in e] for i in items if "rule" in i]
    return [i["chain"] for i in items if "chain" in i], [i["set"] for i in items if "set" in i], rules


def cluster_vxlan_ok(nft_json, peers):
    chains, sets, rules = _loaded(nft_json)
    port = {"match": {"op": "==", "left": {"payload": {"protocol": "udp", "field": "dport"}}, "right": VXLAN_PORT}}
    src = {"match": {"op": "==", "left": {"payload": {"protocol": "ip", "field": "saddr"}}, "right": "@peers"}}
    return (len(chains) == 1 and chains[0].get("hook") == "input" and chains[0].get("type") == "filter"
            and len(sets) == 1 and sorted(sets[0].get("elem") or []) == sorted(peers)
            and rules == [[port, src, {"return": None}], [port, {"drop": None}]])


def cluster_fence_ok(nft_json, vnets):
    chains, _, rules = _loaded(nft_json)
    return (len(chains) == 1 and chains[0].get("hook") == "input" and chains[0].get("type") == "filter"
            and rules == [[{"match": {"op": "==", "left": {"meta": {"key": "ibrname"}}, "right": vnets}}, {"drop": None}]])


class FilterModule:
    def filters(self):
        return {"cluster_tenants_plan": cluster_tenants_plan, "cluster_ctm_account": cluster_ctm_account,
                "cluster_tenants_vnets": cluster_tenants_vnets, "cluster_vnets_bare": cluster_vnets_bare,
                "cluster_vxlan_rules": cluster_vxlan_rules, "cluster_vxlan_ok": cluster_vxlan_ok,
                "cluster_fence_ok": cluster_fence_ok}
