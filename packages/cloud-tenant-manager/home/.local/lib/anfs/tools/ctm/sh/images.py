"""A tenant's images: those the site offers everyone, and the tenant's own, which it saved of its instances.
Pure: JSON in, JSON out. The standard library only.

  images.py list|show|create|remove < request.json

The request (sh/images.sh): {tenant, offer: <cim cluster offer's>, and but for list: name, instances:
<those of the site's file>, made: <the last apply's, model.json's>, quota: <how many it may have>}. The answer:
{rows: [..]} or {error: {field, code, why, exit}}. create and remove say whether it may be done; cim does it.

An own image is the offer's images.own with its owner: this tenant. Another's is not looked at, so what
is said of its name is what is said of one that nobody has.
"""
import json
import re
import sys
import time

NAME = re.compile(r"[a-z]([a-z0-9-]{0,38}[a-z0-9])?")
GIB = 1 << 30


class No(Exception):
    def __init__(self, field, code, why, exit=1):
        super().__init__(why)
        self.error = {"field": field, "code": code, "why": why, "exit": exit}


def own(offer, tenant):
    """The tenant's own of an offer; None where the site keeps none."""
    all_ = (offer.get("images") or {}).get("own")
    return None if all_ is None else [i for i in all_ if i["owner"] == tenant]


def gib(i):
    """An own image's disk in GiB, rounded up: a VM's is not smaller."""
    return -(-i["disk"] // GIB)


def pick(name, images):
    """An image by its name, or by its name without its date: the newest then."""
    exact = [i for i in images if i["name"] == name]
    dated = sorted((i for i in images if re.match(re.escape(name) + r"-[0-9]{8}$", i["name"])), key=lambda i: i["name"])
    return (exact or dated or [None])[-1]


def resolve(name, offer, tenant):
    """What an instance's image names: the tenant's own first, so that one the site adds later changes nothing."""
    return pick(name, own(offer, tenant) or []) or pick(name, offer["images"]["images"])


def names(offer, tenant):
    return [i["name"] for i in offer["images"]["images"] + (own(offer, tenant) or [])]


def rows(offer, tenant):
    out = []
    for kind, images in (("site", offer["images"]["images"]), ("own", own(offer, tenant) or [] if tenant else [])):
        for i in images:
            short = re.sub(r"-[0-9]{8}$", "", i["name"])
            latest = short if short != i["name"] and pick(short, images) is i else ""
            out.append({"name": i["name"], "latest": latest, "kind": kind, **({
                "disk": f"{gib(i)}G", "size": i["size"],
                "created": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(i["created"]))} if kind == "own" else {})})
    return out


def kept(r):
    """The tenant's own image that is named, or No."""
    i = next((i for i in own(r["offer"], r["tenant"]) or [] if i["name"] == r["name"]), None)
    if i is None:
        raise No("name", "unknown", f"{r['tenant']} has no image {r['name']} of its own at {r['offer']['site']}")
    return i


def create(r):
    name, offer, tenant = r["name"], r["offer"], r["tenant"]
    mine = own(offer, tenant)
    if mine is None:
        raise No("site", "unsupported", f"{offer['site']} keeps no images of its tenants' (cim's cluster.yml: tenants: own_images)", 69)
    if not NAME.fullmatch(name):
        raise No("name", "invalid", "an image's name is 1 to 40 lower-case letters, digits and dashes, a letter first", 64)
    if any(i["name"] == name for i in mine):
        raise No("name", "taken", f"{tenant} has an image {name} already: another name, or ctm image remove first", 73)
    if pick(name, offer["images"]["images"]):
        raise No("name", "taken", f"{name} is an image of {offer['site']}'s: another name", 73)
    if len(mine) >= r["quota"]:
        raise No("name", "exhausted", f"over the quota at {offer['site']}: images: {tenant} has {len(mine)}, the quota is {r['quota']}")
    return []


def users(r, i):
    """The instances made from the image; those that are to be, by the file, and are not yet."""
    made, file = r.get("made") or {}, r.get("instances") or {}
    of = sorted(n for n, m in made.items() if m.get("image") == i["volid"])
    return of, sorted(n for n, f in file.items() if isinstance(f, dict) and isinstance(f.get("image"), str)
                      and (resolve(f["image"], r["offer"], r["tenant"]) or {}).get("volid") == i["volid"]
                      and (made.get(n) or {}).get("image_name") != f["image"])


def main(what, r):
    offer = r["offer"]
    if not (offer.get("images") or {}).get("ok"):
        # a site that has none, or one whose storage does not answer now
        raise No("site", "unsupported" if (offer.get("images") or {}).get("offered") is False else "unavailable", f"{offer.get('site')} does not offer images: {(offer.get('images') or {}).get('why') or 'no reason said'}")
    if what == "list":
        return rows(offer, r.get("tenant"))
    if what == "create":
        return create(r)
    i = kept(r)
    made, waiting = users(r, i)
    if what == "remove" and waiting:
        raise No("name", "used", f"{', '.join(waiting)} in {r['tenant']}'s file is to be made from {r['name']}, and is not yet: ctm apply first, or another image")
    return [{**next(x for x in rows(offer, r["tenant"]) if x["kind"] == "own" and x["name"] == i["name"]), "instances": made}]


if __name__ == "__main__":
    try:
        print(json.dumps({"rows": main(sys.argv[1], json.load(sys.stdin))}))
    except No as e:
        print(json.dumps({"error": e.error}))
