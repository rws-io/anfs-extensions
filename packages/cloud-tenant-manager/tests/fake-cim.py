#!/usr/bin/env python3
"""A stand-in for cim network address <args>: the site, its lock and its routers are files in
FAKE_CIM_DIR; who has which address is worked out by cim's own sh/public.py of this checkout, so
that what ctm sends is what cim takes.

  site.json     what the site declares (helper.bash's public_site); not there: no public block
  public.json   cim's state
  router        what the routers have: <public> <private> <open, by commas> a line
  down          there: a router does not take what it is given (cim keeps it, and fails)
  old           there: a cim that has no such command
  busy          a number: so many more calls find another cim at work; timer beside it: the timer's run
  slow          seconds each change takes, the lock held

FAKE_ORDER has a line for each table the routers were given, with the private addresses in it.
"""
import fcntl
import json
import os
import subprocess
import sys
import time

D = os.environ["FAKE_CIM_DIR"]
HERE = os.path.dirname(os.path.abspath(__file__))
PUBLIC = f"{HERE}/../../cloud-infrastructure-manager/home/.local/lib/anfs/tools/cim/sh/public.py"


def end(code, why):
    print(f"cim: {why}", file=sys.stderr)
    sys.exit(code)


def there(name):
    return os.path.exists(f"{D}/{name}")


def python(*args, given=""):
    p = subprocess.run([sys.executable, "-B", PUBLIC, *args], input=given, capture_output=True, text=True,
                       env={**os.environ, "REQUEST": open(f"{D}/site.json").read(), "STATE": f"{D}/public.json", "US": "\x1f"})
    if p.returncode:
        end(p.returncode, p.stderr.strip().splitlines()[-1])
    return p.stdout


def routers(why):
    if there("down"):
        print("  router2  failed  it does not answer on ssh")
        end(1, f"a router did not take it, and may let in what is closed now: {why}")
    rows = [r.split("\x1f") for r in python("list").splitlines()]
    rows = [r for r in rows if r[1] == "attached"]
    with open(f"{D}/router", "w") as f:
        f.write("".join(f"{r[0]} {r[5]} {r[6].replace(' ', ',') or '-'}\n" for r in rows))
    with open(os.environ["FAKE_ORDER"], "a") as f:
        f.write(" ".join(["table", *(r[5] for r in rows)]) + "\n")
    # the table itself is one cim can make
    python("table")


args, site, more = [], "", {}
rest = iter(sys.argv[1:])
for a in rest:
    if a in ("--site", "--address", "--pool"):
        more[a] = next(rest)
    elif a != "--json":
        args.append(a)
if more.get("--site") != "lab":
    end(1, "which site?")
if there("old"):
    end(64, "network has no command address")
if not there("site.json"):
    end(1, "lab has no public addresses: it declares no public_block (~/infra/sites/lab/inventory/group_vars/all.yml)")
what = args.pop(0)
if what == "list":
    keys = ("address", "status", "kind", "owner", "name", "to")
    rows = [r.split("\x1f") for r in python("list").splitlines()]
    print(json.dumps([{**{k: v or None for k, v in zip(keys, r)}, "open": r[6].split()} for r in rows]))
    sys.exit()
if there("busy") and (n := int(open(f"{D}/busy").read())) > 0:
    with open(f"{D}/busy", "w") as f:
        f.write(str(n - 1))
    end(75, "another cim is giving the routers their public addresses still (~/.local/state/public.lock): run this again"
        if there("timer") else "another cim run is changing lab (pid 1, ~/.local/state/run.lock): run this again once it is done")
lock = open(f"{D}/lock", "w")
try:
    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
except BlockingIOError:
    end(75, "another cim run is changing lab (pid 1, ~/.local/state/run.lock): run this again once it is done")
if there("slow"):
    time.sleep(float(open(f"{D}/slow").read()))
if what == "allocate":
    python("allocate", *args, more.get("--address", ""), more.get("--pool", ""))
elif what == "release":
    a, to = python("owned", *args).split()
    if to != "-":
        python("detach", *args)
        routers(f"{a} goes to no VM any more")
    python("release", *args)
elif what == "set":
    python("set", *args, given=sys.stdin.read())
    routers(f"what {args[0]} has is kept")
elif what == "sync":
    routers("the table is kept")
else:
    end(64, f"network address has no command {what}")
