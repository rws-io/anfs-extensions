#!/usr/bin/env python3
"""cim cluster image, as ctm uses it: create <owner> <name> --vm <id> --site <site>, remove <owner> <name>
--site <site>. The images are the offer's own ($FAKE_OFFER), which ctm reads back. $FAKE_OFFER's directory's
image-no, "<exit> <why>", is what it says instead, once. The standard library only.
"""
import json
import os
import sys

offer = os.environ["FAKE_OFFER"]
what, owner, name, *options = sys.argv[1:]
no = os.path.join(os.path.dirname(offer), "image-no")
if os.path.exists(no):
    rc, why = open(no).read().strip().split(" ", 1)
    os.unlink(no)
    print(f"cim: {why}", file=sys.stderr)
    sys.exit(int(rc))
with open(offer) as f:
    o = json.load(f)
own = o["images"]["own"]
if what == "create":
    assert options[0] == "--vm" and options[1].isdigit() and options[2:] == ["--site", "lab"], options
    own.append({"owner": owner, "name": name, "volid": f"nas-images:import/ctm.{owner}.{name}.qcow2",
                "disk": 10 << 30, "size": 300 << 20, "created": 1798825674})
else:
    assert options == ["--site", "lab"], options
    o["images"]["own"] = [i for i in own if (i["owner"], i["name"]) != (owner, name)]
with open(offer, "w") as f:
    json.dump(o, f)
