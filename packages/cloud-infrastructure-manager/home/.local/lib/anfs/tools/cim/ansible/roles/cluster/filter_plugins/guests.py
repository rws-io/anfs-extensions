# The cluster role's filters for the guests: which are replicated (Proxmox storage replication,
# pvesr: each guest's ZFS disks copied to every other member on a schedule) and which HA restarts
# (ha-manager: from its last replica, on another member, when its node is lost). Plain Python, no
# Ansible import, so cim's tests run it on its own (tests/cim.bats). Every input is pvesh's JSON.
#
#   cluster_guests(declared, resources, jobs, ha, rules, status)
#       declared: cluster_declared (members, replication: {schedule, rate, guests} or None, ha);
#       resources: `pvesh get /cluster/resources --type vm`; jobs: `pvesh get /cluster/replication`;
#       ha: `pvesh get /cluster/ha/resources`; rules: `pvesh get /cluster/ha/rules`;
#       status: the rows of `pvesh get /nodes/<member>/replication`. What to do:
#       {guests: [vmid...] (the replicated), create: [{id, guest, target, schedule, rate}],
#        reschedule: [{id, schedule, rate}], remove: [id...], ha_add: [sid...], ha_remove: [sid...],
#        rule_add: [{rule, resources}], rule_remove: [rule...],
#        lines: [[sign, what]...], notes: [...]}
#   cluster_guests_stale(jobs, status)
#       cim's jobs that cannot copy: a guest made anew (a router rebuilt) has its old one's disks on
#       the target, with no snapshot in common. [{id, guest, target, schedule, rate}...], to be
#       deleted (Proxmox takes the old copy away with the job) and made again
#   cluster_guests_verify(plan, replication, ha_status)
#       what is wrong, a line each: anything the plan would still do, a job that failed (replication:
#       {member: `pvesh get /nodes/<member>/replication`}), HA not running (ha_status: `pvesh get
#       /cluster/ha/status/current`)
#
# Which guests: replication.guests, a list of selectors, default [tag:cim, tag:ctm] (every guest
# cim's kinds or ctm make: cim tags each VM cim); `all` is every guest; a number is a VM ID, any
# other word a guest's name. A guest tagged cim-local is never replicated (its own mark: a guest
# whose data is not worth the copies, or that must not move). Templates are left out.
#
# What cim made carries the comment cim (a job, an HA resource): only those are changed or taken
# away. A job or resource made by hand is kept, and counts: a guest replicated by hand to a member
# needs no job of cim's there. HA's guests are the replicated ones (ha: true): on local ZFS a guest
# can only be restarted where a replica of its disks is.

# Guests with the same tag cim-apart-<name> (a pair of routers) are never on one node: an HA rule of
# that name (resource affinity, negative), so HA restarts a lost one where its peer is not.

MARK = "cim"
APART = "cim-apart-"
LOCAL_TAG = "cim-local"
DEFAULT_GUESTS = ["tag:cim", "tag:ctm"]
DEFAULT_SCHEDULE = "*/15"


def _tags(r):
    return [t for t in str(r.get("tags") or "").replace(",", ";").replace(" ", ";").split(";") if t]


def _label(r):
    return "%s %s (%s)" % ("ct" if r.get("type") == "lxc" else "vm", r.get("vmid"), r.get("name") or "-")


def _sid(r):
    return "%s:%s" % ("ct" if r.get("type") == "lxc" else "vm", r.get("vmid"))


def guests_selected(resources, selectors):
    """The guests the selectors pick, by VM ID: not templates, not tagged cim-local."""
    sel = DEFAULT_GUESTS if selectors is None else selectors
    if isinstance(sel, str):
        sel = [sel]
    out = []
    for r in resources or []:
        if r.get("type") not in ("qemu", "lxc") or r.get("template"):
            continue
        tags = _tags(r)
        if LOCAL_TAG in tags:
            continue
        for s in sel:
            s = str(s)
            if (s == "all" or (s.startswith("tag:") and s[4:] in tags)
                    or (s.isdigit() and int(s) == int(r.get("vmid", -1))) or s == r.get("name")):
                out.append(r)
                break
    return sorted(out, key=lambda r: int(r.get("vmid", 0)))


def _rule_resources(rule):
    res = rule.get("resources") or []
    if isinstance(res, dict):
        res = list(res)
    if isinstance(res, str):
        res = res.split(",")
    return sorted(str(x).strip() for x in res if str(x).strip())


def cluster_guests_stale(jobs, status):
    bad = {s.get("id") for s in status or [] if "No common base snapshot" in str(s.get("error") or "")}
    return [{"id": j["id"], "guest": int(j.get("guest", 0)), "target": j.get("target"),
             "schedule": str(j.get("schedule") or DEFAULT_SCHEDULE), "rate": j.get("rate")}
            for j in jobs or [] if j.get("comment") == MARK and j.get("id") in bad]


def cluster_guests(declared, resources, jobs, ha, rules=None, status=None):
    members = list(declared.get("members") or [])
    repl = declared.get("replication")
    out = {"guests": [], "create": [], "reschedule": [], "remove": [], "ha_add": [], "ha_remove": [],
           "rule_add": [], "rule_remove": [],
           "lines": [], "notes": []}
    jobs = list(jobs or [])
    by_guest = {}
    for j in jobs:
        by_guest.setdefault(int(j.get("guest", 0)), []).append(j)
    wanted = set()
    picked = guests_selected(resources, (repl or {}).get("guests")) if repl else []
    schedule = str((repl or {}).get("schedule") or DEFAULT_SCHEDULE)
    rate = (repl or {}).get("rate")
    for r in picked:
        vmid, node = int(r["vmid"]), r.get("node")
        if node not in members:
            out["notes"].append("%s is on %s, not a member of the cluster: not replicated" % (_label(r), node))
            continue
        out["guests"].append(vmid)
        have = by_guest.get(vmid, [])
        used = {int(str(j.get("id", "")).split("-")[-1]) for j in have if str(j.get("id", "")).count("-") == 1
                and str(j.get("id")).split("-")[-1].isdigit()}
        for target in [m for m in members if m != node]:
            mine = [j for j in have if j.get("target") == target]
            if mine:
                j = mine[0]
                wanted.add(j["id"])
                if j.get("comment") == MARK and (str(j.get("schedule") or DEFAULT_SCHEDULE) != schedule
                                                 or (rate is not None and j.get("rate") != rate)):
                    out["reschedule"].append({"id": j["id"], "schedule": schedule, "rate": rate})
                    out["lines"].append(["~", "replication %s (%s to %s): every %s, was %s" % (
                        j["id"], _label(r), target, schedule, j.get("schedule") or DEFAULT_SCHEDULE)])
                continue
            n = 0
            while n in used:
                n += 1
            used.add(n)
            jid = "%d-%d" % (vmid, n)
            wanted.add(jid)
            out["create"].append({"id": jid, "guest": vmid, "target": target, "schedule": schedule, "rate": rate})
            out["lines"].append(["+", "replicate %s from %s to %s, every %s (job %s)" % (_label(r), node, target, schedule, jid)])
    for j in jobs:
        if j.get("comment") == MARK and j.get("id") not in wanted:
            out["remove"].append(j["id"])
            out["lines"].append(["-", "replication %s (guest %s to %s): no longer declared" % (j["id"], j.get("guest"), j.get("target"))])
    for j in cluster_guests_stale([j for j in jobs if j.get("id") in wanted], status):
        out["lines"].append(["~", "replication %s (guest %s to %s): made again, %s has the disks of a guest since rebuilt" % (
            j["id"], j["guest"], j["target"], j["target"])])
    # HA: the replicated guests, when declared
    have_ha = {h.get("sid"): h for h in ha or []}
    want_ha = set()
    if declared.get("ha"):
        for r in picked:
            if int(r["vmid"]) not in out["guests"]:
                continue
            sid = _sid(r)
            want_ha.add(sid)
            if sid not in have_ha:
                out["ha_add"].append(sid)
                out["lines"].append(["+", "ha %s (%s): restarted on another member from its replica" % (sid, r.get("name") or "-")])
    for sid, h in sorted(have_ha.items()):
        if h.get("comment") == MARK and sid not in want_ha:
            out["ha_remove"].append(sid)
            out["lines"].append(["-", "ha %s: no longer declared" % sid])
    # The guests kept apart: a rule for each mark two or more of HA's guests carry
    apart = {}
    for r in picked:
        if _sid(r) in want_ha:
            for t in _tags(r):
                if t.startswith(APART):
                    apart.setdefault(t, []).append(_sid(r))
    have_rules = {x.get("rule"): x for x in rules or []}
    for name, sids in sorted(apart.items()):
        sids = sorted(sids)
        if len(sids) < 2:
            continue
        x = have_rules.pop(name, None)
        if x and (_rule_resources(x) == sids and x.get("type") == "resource-affinity"
                  and x.get("affinity") == "negative" and not int(x.get("disable") or 0)):
            continue
        if x:
            out["rule_remove"].append(name)
        out["rule_add"].append({"rule": name, "resources": ",".join(sids)})
        out["lines"].append(["~" if x else "+", "ha rule %s: %s never on one node" % (name, " and ".join(sids))])
    for name, x in sorted(have_rules.items()):
        if x.get("comment") == MARK and str(name).startswith(APART):
            out["rule_remove"].append(name)
            out["lines"].append(["-", "ha rule %s: no longer declared" % name])
    return out


def cluster_guests_verify(plan, replication, ha_status, want_ha=False):
    problems = ["not as declared: %s" % what for _, what in plan.get("lines") or []]
    mine = set(plan.get("guests") or [])
    for member, rows in sorted((replication or {}).items()):
        for j in rows or []:
            if int(j.get("guest", 0)) not in mine and not j.get("error"):
                continue
            if j.get("error") or int(j.get("fail_count") or 0) > 0:
                problems.append("%s: replication %s to %s failed %s time(s): %s" % (
                    member, j.get("id"), j.get("target"), j.get("fail_count") or 1,
                    str(j.get("error") or "-").strip().splitlines()[-1] if j.get("error") else "-"))
    if want_ha:
        rows = ha_status or []
        quorum = [r for r in rows if r.get("type") == "quorum"]
        if not quorum or str(quorum[0].get("status", "")).upper() != "OK":
            problems.append("HA: no quorum (ha-manager status)")
        services = [r for r in rows if r.get("type") == "service"]
        master = [r for r in rows if r.get("type") == "master"]
        if services and not any("active" in str(m.get("status", "")) for m in master):
            problems.append("HA: no active manager (ha-manager status: master %s)" % (
                master[0].get("status") if master else "none"))
        for r in rows:
            if r.get("type") == "lrm" and any(w in str(r.get("status", "")) for w in ("old timestamp", "dead", "unable")):
                problems.append("HA: %s's local resource manager is %s" % (r.get("node"), r.get("status")))
            if r.get("type") == "service" and r.get("state") in ("error", "fence", "freeze"):
                problems.append("HA: %s is %s" % (r.get("sid"), r.get("state")))
    return problems


class FilterModule:
    def filters(self):
        return {"cluster_guests": cluster_guests, "cluster_guests_stale": cluster_guests_stale,
                "cluster_guests_verify": cluster_guests_verify}
