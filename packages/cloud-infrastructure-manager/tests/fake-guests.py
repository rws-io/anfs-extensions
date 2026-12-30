#!/usr/bin/env python3
"""A fake pvesh and zfs for the cluster role's guests tasks (guests.yml, guests_verify.yml), by the
name it is called by: a cluster's guests, replication jobs, HA resources and rules in $FAKE_GUESTS/
state.json, each member's `zfs list` in $FAKE_GUESTS/<member>.zfs. $FAKE_MEMBER is the member it runs
on; each call that changes something is a line in $FAKE_GUESTS/changes. A job made or scheduled is
tried at once, and fails as Proxmox's does over a dataset with no snapshot in common."""
import json
import os
import sys

HOME, ME = os.environ["FAKE_GUESTS"], os.environ["FAKE_MEMBER"]


def zfs(member):
    path = os.path.join(HOME, member + ".zfs")
    return [x.rstrip("\n").split("\t") for x in open(path)] if os.path.exists(path) else []


def attempt(s, job):
    """One try of a job: what its status says after it"""
    source = next(g["node"] for g in s["guests"] if g["vmid"] == job["guest"])
    mark = "vm-%s-disk-" % job["guest"]
    snaps = [{r[1] for r in zfs(m) if mark in r[0] and "@" in r[0]} for m in (source, job["target"])]
    old = any(mark in r[0] for r in zfs(job["target"]))
    row = {"id": job["id"], "guest": job["guest"], "target": job["target"], "source": source, "last_try": 1, "fail_count": 0}
    if old and not snaps[0] & snaps[1]:
        row.update(fail_count=1, error="No common base snapshot on volume(s) local-zfs:vm-%s-disk-0" % job["guest"])
    s["status"][job["id"]] = row


def main(name, args):
    if name == "zfs" and args[0] == "list":
        print("\n".join("\t".join(r) for r in zfs(ME)))
        return 0
    if name == "pvesh" and args[0] == "get":
        s, path = json.load(open(HOME + "/state.json")), args[1]
        if path == "/cluster/resources":
            out = s["guests"]
        elif path == "/cluster/ha/status/current":
            out = [{"type": "quorum", "status": "OK"}, {"type": "master", "status": "pve1 (active)"}]
        elif path.startswith("/nodes/"):
            out = [r for r in s["status"].values() if r["source"] == path.split("/")[2]]
        else:
            out = s[{"/cluster/replication": "jobs", "/cluster/ha/resources": "ha", "/cluster/ha/rules": "rules"}[path]]
        print(json.dumps(out))
        return 0
    with open(HOME + "/changes", "a") as f:
        f.write(" ".join([ME, name] + args) + "\n")
    if name == "zfs":
        left = [r for r in zfs(ME) if r[0].split("@")[0] != args[-1]]
        with open(os.path.join(HOME, ME + ".zfs"), "w") as f:
            f.writelines("\t".join(r) + "\n" for r in left)
        return 0
    s = json.load(open(HOME + "/state.json"))
    verb, path, o = args[0], args[1], dict(zip([a[2:] for a in args[2::2]], args[3::2]))
    if verb == "create" and path == "/cluster/replication":
        job = dict(o, guest=int(o["id"].split("-")[0]))
        s["jobs"].append(job)
        attempt(s, job)
    elif verb == "create" and path.endswith("/schedule_now"):
        attempt(s, next(j for j in s["jobs"] if j["id"] == path.split("/")[4]))
    elif verb == "create" and path == "/cluster/ha/resources":
        s["ha"].append(o)
    elif verb == "create" and path == "/cluster/ha/rules":
        s["rules"].append(o)
    else:
        print("not faked: %s %s" % (verb, path), file=sys.stderr)
        return 2
    json.dump(s, open(HOME + "/state.json", "w"))
    return 0


sys.exit(main(os.path.basename(sys.argv[0]), sys.argv[1:]))
