#!/usr/bin/env python3
"""A stand-in for OpenTofu, run in a tenant's run directory: it plans from tenant.auto.tfvars.json
against the state at backend.hcl's path, prints a plan's JSON as tofu show does, and applies it to
the stand-in cluster's file (FAKE_PVE_STATE, fake-pve.py's). What the module really makes is the
module's tofu test and tests/provider.bats, not this.

  FAKE_TOFU_LOG    each call's arguments, and whether the token was in its environment
  FAKE_TOFU_FAIL   plan or apply: fail there, quoting the token as a provider's error may,
                   and FAKE_TOFU_QUOTE's text
  FAKE_TOFU_DRIFT  something in the cluster is not as the plan before found it
  FAKE_TOFU_REBUILD an instance that changes is made again, as a provider that cannot change it would
  FAKE_ORDER       a line for each instance made or gone, beside fake-cim.py's
  FAKE_TOFU_WAIT   a file: an apply makes <file>.on and goes on when <file> is there
"""
import json
import os
import re
import sys
import time

args = sys.argv[1:]
wd = next(a.split("=", 1)[1] for a in args if a.startswith("-chdir="))
args = [a for a in args if not a.startswith("-chdir=")]
what = args[0]
token = os.environ.get("PROXMOX_VE_API_TOKEN", "")
with open(os.environ["FAKE_TOFU_LOG"], "a") as f:
    f.write(f"{' '.join(sys.argv[1:])} [token: {'yes' if token else 'no'}]\n")
if os.environ.get("FAKE_TOFU_FAIL") == what:
    print(f"Error: 500 for token {token} (secret {token.split('=')[-1]}) {os.environ.get('FAKE_TOFU_QUOTE', '')}", file=sys.stderr)
    sys.exit(1)

P = "proxmox_"
state_file = re.search(r'path = "(.*)"', open(f"{wd}/backend.hcl").read())[1]
state = json.load(open(state_file)) if os.path.exists(state_file) and os.path.getsize(state_file) else {}
if what == "plan":
    # as a refresh finds them: what ctm did to them itself since, or somebody
    there = json.load(open(os.environ["FAKE_PVE_STATE"]))["vms"]
    for k, r in state.items():
        if k.startswith("vm/") and (v := there.get(str(r[2]["vm_id"]))):
            r[2]["started"], r[2]["on_boot"] = v["status"] == "running", bool(int(v["config"].get("onboot", 1)))


def wanted():
    t = json.load(open(f"{wd}/tenant.auto.tfvars.json"))["tenant"]
    out = {
        "pool": (P + "virtual_environment_pool", None, {"pool_id": t["pool"]}),
        "vnet": (P + "sdn_vnet", None, {"id": t["vnet"], "zone": t["zone"], "tag": t["vni"]}),
        "subnet": (P + "sdn_subnet", None, {"cidr": t["cidr"], "vnet": t["vnet"], "gateway": t["gateway"]}),
        "applier": (P + "sdn_applier", None, {"on_create": True}),
    }
    for n, i in t["instances"].items():
        out[f"image/{n}"] = ("terraform_data", n, {"input": i["image_name"]})
        out[f"vm/{n}"] = (P + "virtual_environment_vm", n, {
            "vm_id": i["vm_id"], "name": i["vm_name"], "node_name": i["node"], "pool_id": t["pool"], "image_name": i["image_name"],
            "cpu": [{"cores": i["cores"]}], "memory": [{"dedicated": i["memory"]}], "disk": [{"size": i["disk"]}],
            "address": i["address"], "bridge": t["vnet"], "started": i["running"], "on_boot": i["running"], **({"drift": 1} if os.environ.get("FAKE_TOFU_DRIFT") else {})})
    return out


def changes(want):
    out = []
    for k in {**state, **want}:
        kind, index, after = want.get(k) or (*state[k][:2], None)
        before = state[k][2] if k in state else None
        if before and after and kind.endswith("_vm"):
            after = {**after, "node_name": before["node_name"]}
        again = before and after and (before.get("image_name") != after.get("image_name") or os.environ.get("FAKE_TOFU_REBUILD") and kind.endswith("_vm"))
        does = (["create"] if before is None else ["delete"] if after is None else ["no-op"] if before == after
                else ["delete", "create"] if again else ["update"])
        out.append({"key": k, "type": kind, "change": {"actions": does, "before": before, "after": after}, **({"index": index} if index else {})})
    return out


def order(what, vm):
    if at := os.environ.get("FAKE_ORDER"):
        with open(at, "a") as f:
            f.write(f"{what} {vm['address'].split('/')[0]}\n")


def apply(plan):
    cluster_file = os.environ["FAKE_PVE_STATE"]
    c = json.load(open(cluster_file))
    for r in plan:
        does, a, b, k = r["change"]["actions"], r["change"]["after"], r["change"]["before"], r["key"]
        if does == ["no-op"]:
            continue
        gone = "delete" in does
        if k == "pool":
            c["pools"].pop(b["pool_id"]) if gone else c["pools"].update({a["pool_id"]: ""})
        elif k == "vnet":
            c["vnets"].pop(b["id"]) if gone else c["vnets"].update({a["id"]: {"def": {"vnet": a["id"], "zone": a["zone"], "tag": a["tag"]}, "subnets": {}}})
        elif k == "subnet" and a:
            c["vnets"][a["vnet"]]["subnets"]["s"] = {"cidr": a["cidr"]}
        elif k.startswith("vm/"):
            if gone:
                c["vms"].pop(str(b["vm_id"]))
                order("gone", b)
            if a:
                if does[-1] == "create":
                    order("made", a)
                c["vms"][str(a["vm_id"])] = {"node": a["node_name"], "pool": a["pool_id"], "status": "running" if a["started"] else "stopped", "disk": a["disk"][0]["size"], "config": {
                    "name": a["name"], "onboot": int(a["on_boot"]), "cores": a["cpu"][0]["cores"], "memory": a["memory"][0]["dedicated"],
                    "net0": f"virtio=02:00:00:00:00:00,bridge={a['bridge']},mtu=1", "ipconfig0": f"gw=x,ip={a['address']}"}}
        if a is None:
            state.pop(k)
        else:
            state[k] = [r["type"], r.get("index"), a]
    c["running"] = c["vnets"]
    json.dump(c, open(cluster_file, "w"))
    json.dump(state, open(state_file, "w"))


if what == "plan":
    if not token:
        sys.exit("no token")
    json.dump(changes({} if "-destroy" in args else wanted()), open(f"{wd}/tfplan", "w"))
elif what == "show":
    print(json.dumps({"resource_changes": json.load(open(f"{wd}/tfplan"))}))
elif what == "apply":
    if not token:
        sys.exit("no token")
    if wait := os.environ.get("FAKE_TOFU_WAIT"):
        open(f"{wait}.on", "w").close()
        while not os.path.exists(wait):
            time.sleep(0.05)
    apply(json.load(open(f"{wd}/tfplan")))
elif what != "init":
    sys.exit(f"fake tofu: {what}?")
