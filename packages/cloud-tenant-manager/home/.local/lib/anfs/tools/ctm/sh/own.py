"""Whether a saved plan (tofu show -json, on stdin) touches only what is this tenant's: its pool, its
networks, its VM IDs. Pure; the standard library only.

  own.py <tenant> <cidr> <number> [<numbers it had, by commas>]

What is its own is worked out here from its name and number (model.py says the scheme), not taken
from the model: a mistake there, or another tenant's state in this one's place, must not pass. ctm's
token may change every tenant's things, so this is what keeps an apply within one.

What is there already may have a number the tenant had before; what is made has the one it has now.
A line per thing that is not its own: <thing> TAB <why>. Exit 1 when there is one.
"""
import json
import re
import sys

P = "proxmox_"
# theirs to nobody: a mark in the state, and SDN's apply
NOBODYS = ("terraform_data", P + "sdn_applier")


def main(plan, tenant, cidr, number, had):
    octet, pool = int(cidr.split(".")[1]), f"ctm/{tenant}"

    def ours(v, digits, numbers):
        """v is <site><tenant, 3 digits><digits more>, the tenant's one of numbers"""
        m = re.fullmatch(rf"([1-9][0-9]*)([0-9]{{3}})([0-9]{{{digits}}})", str(v))
        return bool(m) and int(m[1]) == octet and int(m[2]) in numbers and int(m[3]) > 0

    def vnet(v, numbers):
        return str(v).startswith("t") and ours(str(v)[1:], 1, numbers)

    def wrong(kind, at, numbers, made):
        if kind == P + "virtual_environment_pool":
            if at.get("pool_id") != pool:
                yield f"pool {at.get('pool_id')}", f"its pool is {pool}"
        elif kind == P + "sdn_vnet":
            if not vnet(at.get("id"), numbers):
                yield f"network {at.get('id')}", "the name is not of its number"
            if not ours(at.get("tag"), 1, numbers):
                yield f"network {at.get('id')}", f"VNI {at.get('tag')} is not of its number"
        elif kind == P + "sdn_subnet":
            if not vnet(at.get("vnet"), numbers):
                yield f"subnet {at.get('cidr')}", f"it is on network {at.get('vnet')}"
            if at.get("cidr") not in [f"10.{octet}.{n}.0/24" for n in numbers]:
                yield f"subnet {at.get('cidr')}", "the addresses are not of its number"
        elif kind == P + "virtual_environment_vm":
            vm = f"VM {at.get('vm_id')}"
            if not ours(at.get("vm_id"), 2, numbers):
                yield vm, "the VM ID is not of its number"
            # one taken out of its pool by hand is still its own, and is put back
            if at.get("pool_id") != pool and (made or at.get("pool_id")):
                yield vm, f"it is in pool {at.get('pool_id')}, not {pool}"
            # a card added by hand is the apply's to take away; what is made has none but its own
            for card in (at.get("network_device") or []) if made else []:
                if not vnet(card.get("bridge"), numbers):
                    yield vm, f"a network card is on {card.get('bridge')}"
        else:
            yield kind, "not something ctm makes"

    for r in plan.get("resource_changes") or []:
        c = r["change"]
        if r["type"] in NOBODYS or not set(c["actions"]) - {"no-op", "read"}:
            continue
        for at, numbers, made in ((c.get("before"), {number, *had}, False), (c.get("after"), {number}, True)):
            if at is not None:
                yield from wrong(r["type"], at, numbers, made)


if __name__ == "__main__":
    name, net, now, *before = sys.argv[1:]
    found = dict.fromkeys(main(json.load(sys.stdin), name, net, int(now), [int(n) for n in "".join(before).split(",") if n]))
    for thing, why in found:
        print(f"{thing}\t{why}")
    sys.exit(bool(found))
