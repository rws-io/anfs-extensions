"""The cluster role's apitoken filter: cim's own Proxmox API token, the one its OpenTofu layers
(network, services) use, against what the cluster has. A credential cim makes is cim's, made
again on a restore (anfs-j0v8), as the truenas kind's API key is.

  cluster_token(users, roles, acls, tokens, have_file, account=None)

users     pveum user list (a list: userid, ...)
roles     pveum role list (a list: roleid, privs: "A,B" or a list, special)
acls      pveum acl list (a list: path, roleid, type user|token|group, ugid, propagate)
tokens    pveum user token list USER ([] when USER does not exist: tokenid, privsep, ...)
have_file whether cim keeps the token's secret (the site's secrets/cluster/proxmox-api-token)
account   whose: {user, token, what, strict, grants: [{path, role, privs, propagate}]}; none is cim's
          own (CIM); ctm's is the tenants filter's (cluster_ctm_account). strict: the rights it
          has beside its grants (an ACL, a group) are taken away, a - line each

Returns {lines: [[sign, what]], notes, problems (verify: every line), pre: [[argv]...] (before the
token: the user, the role, the user's ACL), remove (the token is deleted first), create (the token
is made: its secret is printed once, then kept by cim), post: [[argv]...] (the token's ACL)}.

The user is USER (the pve realm: no Linux account, nothing on the nodes but /etc/pve); the token
TOKEN, privilege-separated (privsep 1: it has only its own ACL, within the user's), so the role is
on / for both. The role ROLE holds what the router, vyos and telemetry kinds' resources need, from
bpg/proxmox's calls (PVE's API's permission checks):

  VMs (proxmox_virtual_environment_vm: create, configure, start, delete, the guest agent's
  addresses)   VM.Allocate VM.Audit VM.Config.* VM.PowerMgmt, VM.GuestAgent.Audit (PVE 9) or
               VM.Monitor (PVE 8)
  disks, cloud-init and uploads (import_from, proxmox_virtual_environment_file's import content
  over the API, the datastores' contents; bpg reads a datastore's config, GET /storage/{id}, before
  uploading a snippet, and that needs Datastore.Allocate: found on node2)   Datastore.Allocate
               Datastore.AllocateSpace Datastore.AllocateTemplate
               Datastore.Audit
  a NIC on a bridge (PVE 8+)   SDN.Use SDN.Audit
  proxmox_download_file (download-url: Sys.Audit and Sys.Modify on the node), the telemetry kind's
  metric server (/cluster/metrics/server: Sys.Modify on /), the nodes' state   Sys.Audit Sys.Modify

Unverified against a real cluster's calls; a privilege the cluster does not know (VM.Monitor on
PVE 9, VM.GuestAgent.Audit on PVE 8) is left out: what it knows is the Administrator role's
privileges. A role that differs is set to exactly this.
"""

USER = "cim@pve"
TOKEN = "cim"
TOKEN_ID = f"{USER}!{TOKEN}"
ROLE = "cim"
MARK = "cim"

PRIVS = [
    "Datastore.Allocate", "Datastore.AllocateSpace", "Datastore.AllocateTemplate", "Datastore.Audit",
    "SDN.Audit", "SDN.Use",
    "Sys.Audit", "Sys.Modify",
    "VM.Allocate", "VM.Audit",
    "VM.Config.CDROM", "VM.Config.CPU", "VM.Config.Cloudinit", "VM.Config.Disk", "VM.Config.HWType",
    "VM.Config.Memory", "VM.Config.Network", "VM.Config.Options",
    "VM.GuestAgent.Audit", "VM.Monitor", "VM.PowerMgmt",
]
# one of these, whichever the cluster knows (VM.Monitor went in PVE 9)
EITHER = ("VM.GuestAgent.Audit", "VM.Monitor")


def privs_of(role):
    p = (role or {}).get("privs") or []
    if isinstance(p, str):
        p = [x for x in p.replace(" ", ",").split(",") if x]
    if isinstance(p, dict):
        p = [k for k, v in p.items() if v]
    return sorted(set(p))


def want_privs(roles):
    admin = next((r for r in roles if r.get("roleid") == "Administrator"), None)
    known = set(privs_of(admin)) if admin else set(PRIVS)
    want = [p for p in PRIVS if p in known]
    if EITHER[0] in want and EITHER[1] in want:
        want.remove(EITHER[1])
    return want


# cim's own account: one role on /. what: whose it is, in the plan's line
CIM = {"user": USER, "token": TOKEN, "what": "the API token's", "strict": False,
       "grants": [{"path": "/", "role": ROLE, "privs": None, "propagate": 1}]}


def _on(v):
    return str(1 if v is None else v) in ("1", "True", "true")


def has_acl(acls, kind, ugid, grant):
    return any(a.get("path") == grant["path"] and a.get("type") == kind and a.get("ugid") == ugid
               and a.get("roleid") == grant["role"] and _on(a.get("propagate")) == _on(grant["propagate"])
               for a in acls)


def acl_cmd(verb, kind, ugid, path, role, propagate=None):
    cmd = ["pveum", "acl", verb, path, "--users" if kind == "user" else "--tokens", ugid, "--roles", role]
    return cmd + ([] if propagate is None else ["--propagate", str(propagate)])


def cluster_token(users, roles, acls, tokens, have_file, account=None):
    users, roles, acls, tokens = users or [], roles or [], acls or [], tokens or []
    acc = account or CIM
    user, token, grants = acc["user"], acc["token"], acc["grants"]
    token_id = f"{user}!{token}"
    lines, notes, pre, post = [], [], [], []
    remove = create = False

    have_user = next((u for u in users if u.get("userid") == user), None)
    if have_user is None:
        lines.append(["+", f"user {user}: {acc['what']}"])
        pre.append(["pveum", "user", "add", user, "--comment", MARK])
    elif acc["strict"] and have_user.get("groups"):
        g = have_user["groups"]
        lines.append(["-", f"user {user}: out of its groups ({g if isinstance(g, str) else ','.join(g)}), whose rights it had"])
        pre.append(["pveum", "user", "modify", user, "--groups", ""])

    admin = next((r for r in roles if r.get("roleid") == "Administrator"), None)
    for name in dict.fromkeys(g["role"] for g in grants):
        privs = next(g["privs"] for g in grants if g["role"] == name)
        want = want_privs(roles) if privs is None else [p for p in privs if not admin or p in privs_of(admin)]
        have = next((r for r in roles if r.get("roleid") == name), None)
        if have is None:
            of = f"{len(want)} privileges (VMs, datastores, SDN, Sys.Audit, Sys.Modify)" if privs is None else ", ".join(want)
            lines.append(["+", f"role {name}: {of}"])
            pre.append(["pveum", "role", "add", name, "--privs", ",".join(want)])
        elif privs_of(have) != sorted(want):
            more = sorted(set(want) - set(privs_of(have)))
            less = sorted(set(privs_of(have)) - set(want))
            what = ", ".join(([f"+{p}" for p in more]) + ([f"-{p}" for p in less]))
            lines.append(["~", f"role {name}: {what}"])
            pre.append(["pveum", "role", "modify", name, "--privs", ",".join(want)])

    # a strict account's other rights: taken away first
    if acc["strict"]:
        for a in acls:
            kind, ugid = a.get("type"), a.get("ugid")
            if (kind, ugid) not in (("user", user), ("token", token_id)):
                continue
            if any(a.get("path") == g["path"] and a.get("roleid") == g["role"] for g in grants):
                continue
            lines.append(["-", f"acl {a.get('path')} {ugid}: role {a.get('roleid')}, not one cim gives it"])
            pre.append(acl_cmd("delete", kind, ugid, a.get("path"), a.get("roleid")))

    for g in grants:
        if not has_acl(acls, "user", user, g):
            lines.append(["+", f"acl {g['path']} {user}: role {g['role']}"])
            pre.append(acl_cmd("modify", "user", user, g["path"], g["role"], g["propagate"]))

    tok = next((t for t in tokens if t.get("tokenid") == token), None)
    if tok is not None and not have_file:
        lines.append(["-", f"api token {token_id}: its secret is not in cim's state, and Proxmox shows it only "
                           "when it is made; it is deleted and made again (a copy elsewhere, fnox's, stops working)"])
        notes.append(f"api token {token_id} exists and cim keeps no secret for it (a restore, or a new site host): "
                     "apply deletes it and makes it again")
        remove = True
        tok = None
    elif tok is not None and not _on(tok.get("privsep")):
        lines.append(["-", f"api token {token_id}: not privilege-separated; it is deleted and made again"])
        remove = True
        tok = None
    if tok is None:
        lines.append(["+", f"api token {token_id}"])
        create = True

    for g in grants:
        if create or not has_acl(acls, "token", token_id, g):
            if not create:
                lines.append(["+", f"acl {g['path']} {token_id}: role {g['role']}"])
            post.append(acl_cmd("modify", "token", token_id, g["path"], g["role"], g["propagate"]))

    return {"lines": lines, "notes": notes, "problems": [w for _, w in lines], "pre": pre,
            "remove": remove, "create": create, "post": post}


class FilterModule:
    def filters(self):
        return {"cluster_token": cluster_token}
