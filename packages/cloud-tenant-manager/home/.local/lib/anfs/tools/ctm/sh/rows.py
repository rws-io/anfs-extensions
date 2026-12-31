"""A saved plan's changes (tofu show -json) as ctm says them: <thing> TAB <change> TAB <detail>, a
line each, in the order they are made. Nothing for no change. Pure; the standard library only.

  rows.py < plan.json        the rows
  rows.py lost < plan.json   the instances whose disk it would lose, or shrink, with nobody having
                             asked: <thing> TAB <why>, exit 1 when there is one
"""
import json
import re
import sys

THINGS = {
    "proxmox_virtual_environment_pool": "pool",
    "proxmox_sdn_vnet": "network",
    "proxmox_sdn_subnet": "subnet",
    "proxmox_virtual_environment_vm": "instance",
}
# what changing it does to a running instance, or to nobody
MARKS = ("terraform_data",)


def differs(before, after, path=""):
    """The attributes that change, as dotted names; what is only known after apply is left out."""
    if isinstance(before, dict) and isinstance(after, dict):
        return [d for k in after for d in differs(before.get(k), after[k], f"{path}.{k}" if path else k)]
    if isinstance(before, list) and isinstance(after, list) and len(before) == len(after):
        return [d for b, a in zip(before, after) for d in differs(b, a, path)]
    return [] if before == after else [path]


def power(c, attributes):
    """What an update in place does to whether the instance runs."""
    was, will = ((c.get(k) or {}).get("started", True) for k in ("before", "after"))
    if was and not will:
        return ": its power is cut"
    if will and not was:
        return ": it is started"
    return ": it restarts" if will and attributes - {"disk.size", "on_boot"} else ""


def main(plan):
    rows, applies = [], False
    for r in plan.get("resource_changes") or []:
        c, kind = r["change"], r["type"]
        does = [a for a in c["actions"] if a not in ("no-op", "read")]
        if not does or kind in MARKS:
            continue
        if kind == "proxmox_sdn_applier":
            applies = True
            continue
        if kind not in THINGS:
            raise SystemExit(f"rows.py: {kind} is not something ctm makes")
        name = r.get("index")
        thing = THINGS[kind] + (f" {name}" if name is not None else "")
        at = c.get("after") or c.get("before") or {}
        if kind == "proxmox_virtual_environment_vm":
            disk = (at.get("disk") or [{}])[0]
            what = (f"VM {at.get('vm_id')} on {at.get('node_name')}: {(at.get('cpu') or [{}])[0].get('cores')} cores, "
                    f"{(at.get('memory') or [{}])[0].get('dedicated')}M, {disk.get('size')}G"
                    + ("" if at.get("started", True) else ", shut down"))
        else:
            what = str(at.get("pool_id") or at.get("cidr") or at.get("id") or "")
        if sorted(does) == ["create", "delete"]:
            rows.append((thing, "remove", f"{what}: rebuilt, what is on its disk is lost" if thing.startswith("instance") else f"{what}: made again"))
            continue
        if does == ["update"]:
            attributes = set(differs(c.get("before"), c.get("after")))
            what = re.sub(r"[\t\n]", " ", ", ".join(sorted(attributes)))
            if kind == "proxmox_virtual_environment_vm":
                what += power(c, attributes)
        elif does == ["delete"] and thing.startswith("instance"):
            what += ": its disk goes with it"
        rows.append((thing, {"create": "create", "update": "update", "delete": "remove"}[does[0]], what))
    order = ["pool", "network", "subnet", "instance"]
    rows.sort(key=lambda r: (order.index(r[0].split()[0]), r[0]))
    if applies:
        rows.append(("sdn", "run", "applied on every node, with whatever else is pending in it"))
    return rows


def lost(plan):
    """An instance is made again for another image, for another number of its tenant's (its VM ID), or
    when its making had failed. For anything else, a change of size first of all, it never is."""
    changes = plan.get("resource_changes") or []
    images = {r.get("index") for r in changes if r["type"] == "terraform_data" and set(r["change"]["actions"]) - {"no-op", "read"}}
    for r in changes:
        if r["type"] != "proxmox_virtual_environment_vm":
            continue
        c, name = r["change"], r.get("index")
        was, will = (c.get(k) or {} for k in ("before", "after"))
        if set(c["actions"]) == {"create", "delete"}:
            if name not in images and was.get("vm_id") == will.get("vm_id") and r.get("action_reason") != "replace_because_tainted":
                why = ", ".join(sorted({".".join(str(p) for p in path if not isinstance(p, int)) for path in c.get("replace_paths") or []}))
                yield f"instance {name}", f"it would be made again, what is on its disk lost, and its image is the same{why and f' ({why})'}"
        elif "update" in c["actions"]:
            has, asked = (((x.get("disk") or [{}])[0] or {}).get("size") or 0 for x in (was, will))
            if asked < has:
                yield f"instance {name}", f"its disk has {has}G and its file says {asked}G: a disk grows, and does not get smaller"


if __name__ == "__main__":
    if sys.argv[1:] == ["lost"]:
        found = list(lost(json.load(sys.stdin)))
        for row in found:
            print("\t".join(row))
        sys.exit(bool(found))
    for row in main(json.load(sys.stdin)):
        print("\t".join(row))
