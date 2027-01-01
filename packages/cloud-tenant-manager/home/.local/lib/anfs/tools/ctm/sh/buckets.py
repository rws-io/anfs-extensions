"""A tenant's buckets and their keys: the site's list of names, and Garage's admin API. The standard
library only.

The list (buckets.json of a site's state, 0600) says whose a name is, and is the only place that does:
Garage has no tenants. It is not in the tenants' files, as a bucket is data and not a wish: a line gone from a
file must not be one. No secret is in it: a key's comes once, in the answer that makes the key, and
ctm's token at Garage cannot ask for it again.

    {"buckets": {<name>: {owner, id, max_size (GiB), public, cors_origins, created, keys: {<name>: {id, access, created}}}},
     "released": {<name>: {owner, at}}}

An owner is <env>/<tenant>, whole: a tenant of the same name in another environment is another tenant.

  buckets.py <what> < request.json     {site, list: <path>, owner: <env>/<tenant>, offer: <cim's offer's buckets>, ..}

  list              {rows}: each bucket, its bytes and objects as Garage has them (asked: false: not asked)
  create            name, max_size, public, cors_origins, quota (GiB)
  update            name, and what of max_size, public, cors_origins is to change, quota
  remove            name, force: with what is in it
  key-list          bucket ("": every one)
  key-create        bucket, name, access: {.., access_key_id, secret_access_key}
  key-remove        bucket, name
  test              {checks: [[thing, ok|failed, detail]..]}

A refusal is {"error": {field, code, why, exit}} and 1. The list is locked for each change, and is written
before Garage is asked for a bucket: a run that ends in between leaves a name that is pending, its
tenant's, which the next create of it takes up, or remove takes away.

After each change a copy of it goes off this host: to the site's share for snapshots, when that is mounted here
(SHARE/ctm/<site>/buckets-<time>.json, the last COPIES of them). No copy is a warning in the answer, never a refusal.
"""
import base64
import contextlib
import datetime
import fcntl
import hashlib
import hmac
import http.client
import json
import os
import re
import socket
import ssl
import subprocess
import sys
import time
import urllib.parse
import xml.etree.ElementTree as ET

NAME = re.compile(r"[a-z0-9][a-z0-9-]{1,61}[a-z0-9]")
KEY = re.compile(r"[a-z]([a-z0-9-]{0,18}[a-z0-9])?")
ORIGIN = re.compile(r"\*|https?://[a-z0-9]([a-z0-9.-]*[a-z0-9])?(:[0-9]{1,5})?")
ACCESS = {"read_write": {"read": True, "write": True}, "read_only": {"read": True, "write": False}}
HELD = 30 * 86400  # a removed bucket's name is its tenant's for so long: others still have it in links
ORIGINS, KEYS = 10, 10
SHARE, COPIES, COPY_TIME = "/mnt/nas/snapshots", 10, 10
WARNINGS = []
GIB = 2**30


class No(Exception):
    def __init__(self, field, code, why, exit=1):
        super().__init__(why)
        self.said = {"field": field, "code": code, "why": why, "exit": exit}


class Refused(Exception):
    """Garage's answer, not 200."""

    def __init__(self, method, status, why):
        super().__init__(f"{method}: {status} {why}".rstrip())
        self.status = status


# --- Garage ---------------------------------------------------------------------------------------

class To(http.client.HTTPSConnection):
    """https to the NAS's own address, whatever name is asked for."""

    def __init__(self, address, port, name, context):
        super().__init__(name, port, timeout=30, context=context)
        self.address = address

    def connect(self):
        raw = socket.create_connection((self.address, self.port), 10)
        raw.settimeout(self.timeout)
        self.sock = self._context.wrap_socket(raw, server_hostname=self.host)


def sign(method, host, path, query, region, key, secret, body, more):
    """A request's headers with S3's signature (AWS's version 4)."""
    now = datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    digest = hashlib.sha256(body).hexdigest()
    signed = dict(sorted({"host": host, "x-amz-content-sha256": digest, "x-amz-date": now, **more}.items()))
    names, scope = ";".join(signed), f"{now[:8]}/{region}/s3/aws4_request"
    canonical = "\n".join([method, path, query, *(f"{k}:{v}" for k, v in signed.items()), "", names, digest])
    k = b"AWS4" + secret.encode()
    for part in scope.split("/"):
        k = hmac.new(k, part.encode(), hashlib.sha256).digest()
    text = "\n".join(["AWS4-HMAC-SHA256", now, scope, hashlib.sha256(canonical.encode()).hexdigest()])
    return {**signed, "authorization": f"AWS4-HMAC-SHA256 Credential={key}/{scope}, SignedHeaders={names}, "
                                       f"Signature={hmac.new(k, text.encode(), hashlib.sha256).hexdigest()}"}


class Garage:
    def __init__(self, offer):
        self.o = offer
        at = urllib.parse.urlsplit(offer["admin"])
        self.address, self.port = at.hostname, at.port
        try:
            with open(offer["token_file"]) as f:
                self.token = f.readline().strip()
            self.admin = ssl.create_default_context(cafile=offer["admin_certificate"])
        except OSError as e:
            raise No("site", "unavailable", f"the storage's token or certificate does not read: {e.strerror or e}") from None
        # the buckets' own port is on the same NAS, asked at its address; its certificate may be the
        # site's or cim's own, and its name is the offer's
        self.public = ssl.create_default_context()
        self.public.load_verify_locations(cafile=offer["admin_certificate"])

    def call(self, method, params=None, body=None):
        path = f"/v2/{method}" + (f"?{urllib.parse.urlencode(params)}" if params else "")
        c = To(self.address, self.port, self.address, self.admin)
        try:
            c.request("POST" if body is not None or method.startswith("Delete") else "GET", path,
                      json.dumps(body).encode() if body is not None else b"",
                      {"Authorization": f"Bearer {self.token}", "Content-Type": "application/json"})
            r = c.getresponse()
            out = r.read()
        finally:
            c.close()
        if r.status != 200:
            try:
                why = json.loads(out).get("message") or ""
            except (ValueError, AttributeError):
                why = ""
            raise Refused(method, r.status, why)
        return json.loads(out) if out.strip() else None

    def info(self, bucket):
        """A bucket as Garage has it, None when it has none of that name."""
        try:
            return self.call("GetBucketInfo", {"globalAlias": bucket})
        except Refused as e:
            if e.status == 404:
                return None
            raise

    def empty(self, bucket, at, owner):
        """All of a bucket's objects and unfinished uploads removed, with a key made for it."""
        key = self.call("CreateKey", body={"name": f"{owner}/{bucket}/ctm-empty"})
        try:
            self.call("AllowBucketKey", body={"bucketId": at, "accessKeyId": key["accessKeyId"], "permissions": {"read": True, "write": True}})

            def s3(method, path, query, body=b"", more=None):
                query = urllib.parse.urlencode(sorted(query.items()), quote_via=urllib.parse.quote)
                host = f"{self.o['domain']}:{self.o['port']}"
                path = urllib.parse.quote(f"/{bucket}{path}")
                c = To(self.o["address"], self.o["port"], self.o["domain"], self.public)
                try:
                    c.request(method, f"{path}?{query}", body,
                              sign(method, host, path, query, self.o["region"], key["accessKeyId"], key["secretAccessKey"], body, more or {}))
                    r = c.getresponse()
                    out = r.read()
                finally:
                    c.close()
                if r.status not in (200, 204):
                    raise Refused(f"S3 {method}", r.status, "")
                x = ET.fromstring(out) if out.strip() else ET.Element("none")
                for e in x.iter():
                    e.tag = e.tag.rpartition("}")[2]
                return x

            while names := [e.findtext("Key") for e in s3("GET", "/", {"list-type": "2", "max-keys": "1000"}).iter("Contents")]:
                x = ET.Element("Delete")
                for n in names:
                    ET.SubElement(ET.SubElement(x, "Object"), "Key").text = n
                ET.SubElement(x, "Quiet").text = "true"
                body = ET.tostring(x, encoding="utf-8")
                out = s3("POST", "/", {"delete": ""}, body, {"content-md5": base64.b64encode(hashlib.md5(body).digest()).decode()})
                if (bad := out.find("Error")) is not None:
                    raise Refused("S3 DeleteObjects", 200, bad.findtext("Code"))
            while ups := [(e.findtext("Key"), e.findtext("UploadId")) for e in s3("GET", "/", {"uploads": ""}).iter("Upload")]:
                for name, up in ups:
                    s3("DELETE", f"/{name}", {"uploadId": up})
        finally:
            with contextlib.suppress(Refused, OSError, http.client.HTTPException):
                self.call("DeleteKey", {"id": key["accessKeyId"]})


@contextlib.contextmanager
def gone():
    """What is not there is as well as removed."""
    try:
        yield
    except Refused as e:
        if e.status != 404:
            raise


# --- The list -------------------------------------------------------------------------------------

def who(owner):
    """An owner as it is told of it."""
    return owner.rpartition("/")[2]


def copy(path, to):
    """The list as it is now, to a directory of its own, and the oldest copies away."""
    os.makedirs(to, mode=0o700, exist_ok=True)
    with open(path, "rb") as f:
        data = f.read()
    at = os.path.join(to, datetime.datetime.now(datetime.timezone.utc).strftime("buckets-%Y%m%dT%H%M%S.%fZ.json"))
    with open(os.open(at + ".new", os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "wb") as f:
        f.write(data)
        f.flush()
        os.fsync(f.fileno())
    os.replace(at + ".new", at)
    for old in sorted(n for n in os.listdir(to) if re.fullmatch(r"buckets-[0-9T.]+Z\.json", n))[:-COPIES]:
        os.remove(os.path.join(to, old))


def copied(path, site):
    """Off this host, or a warning. ANFS_CTM_SNAPSHOTS is another directory than the share, mounted or not."""
    share = os.environ.get("ANFS_CTM_SNAPSHOTS")
    if not share:
        # read there, and never asked of the share itself: a NAS that is away holds whoever looks at it
        with open("/proc/self/mounts") as f:
            if SHARE not in (line.split()[1] for line in f):
                return
        share = SHARE
    try:
        # in a process of its own, which can be ended when the NAS does not answer
        done = subprocess.run([sys.executable, "-IB", os.path.abspath(__file__), "copy", path, os.path.join(share, "ctm", site)],
                              stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=COPY_TIME)
        why = (done.stderr.strip().splitlines() or ["it failed"])[-1] if done.returncode else ""
    except (OSError, subprocess.TimeoutExpired) as e:
        why = f"no answer in {COPY_TIME} s" if isinstance(e, subprocess.TimeoutExpired) else str(e)
    if why:
        WARNINGS.append(f"no copy of {site}'s list of buckets was made in {share}: {why}. The change itself is kept; the next one copies it")


class List:
    def __init__(self, path, change, site):
        self.path, self.change, self.site, self.changed = path, change, site, False

    def __enter__(self):
        if self.change:
            os.makedirs(os.path.dirname(self.path), mode=0o700, exist_ok=True)
            self.lock = open(self.path + ".lock", "a")
            for left in range(300, -1, -1):
                try:
                    fcntl.flock(self.lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    break
                except BlockingIOError:
                    if not left:
                        raise No("site", "locked", "another ctm changes this site's buckets", 75) from None
                    time.sleep(0.1)
        try:
            with open(self.path) as f:
                self.all = json.load(f)
        except FileNotFoundError:
            self.all = {"buckets": {}, "released": {}}
        self.buckets, self.released = self.all["buckets"], self.all["released"]
        return self

    def __exit__(self, *_):
        if self.change:
            if self.changed:  # with the lock: the newest copy is the newest list
                copied(self.path, self.site)
            self.lock.close()

    @contextlib.contextmanager
    def unlocked(self):
        """What takes long, with the list free for others; read again after it."""
        self.save()
        self.lock.close()
        yield
        self.__enter__()

    def save(self):
        with open(os.open(self.path + ".new", os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as f:
            json.dump(self.all, f, indent=1, sort_keys=True)
            f.write("\n")
            f.flush()
            os.fsync(f.fileno())
        os.replace(self.path + ".new", self.path)
        self.changed = True

    def of(self, owner, name, field="name"):
        b = self.buckets.get(name)
        # another's is as one that is not there
        if not b or b["owner"] != owner:
            raise No(field, "unknown", f"{who(owner)} has no bucket {name}")
        return b


def settings(r):
    """What of a bucket's settings a request says, checked."""
    out = {}
    if r.get("max_size") is not None:
        m = re.fullmatch(r"([1-9][0-9]{0,5})([GT])", str(r["max_size"]))
        if not m:
            raise No("max_size", "invalid", f"{r['max_size']} is not a size: write 5G or 1T")
        out["max_size"] = int(m[1]) * {"G": 1, "T": 1024}[m[2]]
    if r.get("public") is not None:
        out["public"] = bool(r["public"])
    if r.get("cors_origins") is not None:
        out["cors_origins"] = list(dict.fromkeys(r["cors_origins"]))
        for o in out["cors_origins"]:
            if not ORIGIN.fullmatch(o):
                raise No("cors_origin", "invalid", f"{o} is not an origin: https://app.example.com, with no path, or *")
        if len(out["cors_origins"]) > ORIGINS:
            raise No("cors_origin", "invalid", f"{ORIGINS} origins at most")
    return out


def fits(l, r, name, size):
    """A size, against the tenant's quota and what the site has for all buckets."""
    others = {k: b for k, b in l.buckets.items() if k != name}
    mine = sum(b["max_size"] for b in others.values() if b["owner"] == r["owner"]) + size
    if mine > r["quota"]:
        raise No("max_size", "quota", f"over the quota at {r['site']}: storage: {mine}G asked for, the quota is {r['quota']}G")
    left = r["offer"]["limit"] // GIB - sum(b["max_size"] for b in others.values())
    if size > left:
        raise No("max_size", "exhausted", f"{r['site']} has {max(left, 0)}G of storage left to give, and {size}G is asked for")


def wanted(b):
    """A bucket's settings as Garage takes them."""
    cors = [{"AllowedOrigin": b["cors_origins"], "AllowedMethod": ["GET", "HEAD", "PUT", "POST", "DELETE"], "AllowedHeader": ["*"],
             "ExposeHeader": ["ETag"], "MaxAgeSeconds": 3600}] if b["cors_origins"] else []
    return {"quotas": {"maxSize": b["max_size"] * GIB, "maxObjects": None}, "corsRules": cors,
            "websiteAccess": {"enabled": True, "indexDocument": "index.html"} if b["public"] else {"enabled": False}}


def shown(r, name, b, have=None):
    o = r["offer"] or {}
    domain = o.get("domain")
    return {"name": name, "site": r["site"], "status": "pending" if not b.get("id") else "removing" if b.get("removing") else "ok", "max_size": f"{b['max_size']}G",
            "public": b["public"], "cors_origins": b["cors_origins"], "url": f"https://{name}.{domain}" if domain else None,
            "endpoint": o.get("endpoint"), "region": o.get("region"), "certificate": o.get("certificate"),
            "bytes": have["bytes"] if have else None, "objects": have["objects"] if have else None, "keys": len(b["keys"])}


# --- What is asked --------------------------------------------------------------------------------

def rows(r, l, g):
    out, asked, why = [], g is not None, ""
    for name, b in sorted(l.buckets.items()):
        if b["owner"] != r["owner"] or r.get("name") and name != r["name"]:
            continue
        have = None
        if asked and b.get("id"):
            try:
                have = g.info(name)
            except (Refused, OSError, http.client.HTTPException) as e:
                asked, why = False, str(e)
        out.append(shown(r, name, b, have))
    return {"rows": out, "asked": asked, "why": why}


def create(r, l, g):
    name, want = r["name"], {"max_size": 1, "public": False, "cors_origins": [], **settings(r)}
    if not NAME.fullmatch(name) or name.startswith(("xn--", "cim-")):
        raise No("name", "invalid", "a bucket's name is 3 to 63 lower-case letters, digits and dashes, a letter or digit first and last, "
                 "and does not begin xn-- or cim-")
    had, held = l.buckets.get(name), l.released.get(name)
    if had and had["owner"] == r["owner"] and had.get("id"):
        raise No("name", "taken", f"{who(r['owner'])} has a bucket {name} already", 73)
    # whose it is, and whether it is there or was, is not said
    taken = No("name", "taken", f"the name {name} is taken: a bucket's name is its own among all tenants'", 73)
    if had and had["owner"] != r["owner"] or held and held["owner"] != r["owner"] and time.time() < held["at"] + HELD:
        raise taken
    fits(l, r, name, want["max_size"])
    at = had and had.get("trying")
    b = l.buckets[name] = {"owner": r["owner"], "created": int(time.time()), "keys": {}, "trying": True, **want}
    l.save()
    try:
        have = g.info(name) if at else None
        if have and have["objects"]:
            raise Refused("CreateBucket", 409, "")  # not what a create of this tenant's left
        made = have or g.call("CreateBucket", body={"globalAlias": name})
        g.call("UpdateBucket", {"id": made["id"]}, wanted(b))
    except Refused as e:
        if e.status == 409:  # Garage has it and the list does not: not this tenant's to take
            del l.buckets[name]
            l.save()
            raise taken from None
        raise
    b["id"] = made["id"]
    del b["trying"]
    l.released.pop(name, None)
    l.save()
    return shown(r, name, b, {"bytes": 0, "objects": 0})


def update(r, l, g):
    b, want = l.of(r["owner"], r["name"]), settings(r)
    if not b.get("id"):
        raise No("name", "pending", f"{r['name']} was not made to its end: create it again, or remove it")
    if b.get("removing"):
        raise No("name", "pending", f"{r['name']} is being removed: remove it again if that did not end")
    changed = sorted(k for k, v in want.items() if b[k] != v)
    if "max_size" in changed and want["max_size"] > b["max_size"]:
        fits(l, r, r["name"], want["max_size"])
    # given to Garage even when nothing differs: that is how one changed by hand is put back
    g.call("UpdateBucket", {"id": b["id"]}, wanted({**b, **want}))
    b.update(want)
    l.save()
    return {**shown(r, r["name"], b, g.info(r["name"])), "changed": changed}


def remove(r, l, g):
    name = r["name"]
    b, have = l.of(r["owner"], name), g.info(name)
    if have:
        full = have["objects"] or have.get("unfinishedUploads") or have.get("unfinishedMultipartUploads")
        if full and not r.get("force"):
            raise No("name", "not_empty", f"{name} has {have['objects']} objects in it ({have['bytes']} bytes): force removes them too, for good")
        if r.get("dry"):
            return {"name": name, "objects": have["objects"], "bytes": have["bytes"]}
        if full:
            # the keys first: nothing is written to it while it is emptied
            for k in list(b["keys"]):
                with gone():
                    g.call("DeleteKey", {"id": b["keys"][k]["id"]})
                del b["keys"][k]
                l.save()
            # no key is made to it meanwhile; a run that ends in between leaves it so, and remove --force goes on
            b["removing"] = True
            with l.unlocked():
                g.empty(name, have["id"], r["owner"])
            if name not in l.buckets or l.buckets[name].get("id") != have["id"]:   # another run was first
                return {"name": name, "objects": have["objects"], "bytes": have["bytes"]}
            b = l.buckets[name]
        try:
            with gone():
                g.call("DeleteBucket", {"id": have["id"]})
        except Refused as e:
            if e.status != 409:
                raise
            raise No("name", "not_empty", f"{name} has objects in it: something wrote to it meanwhile") from None
    elif r.get("dry"):
        return {"name": name, "objects": 0, "bytes": 0}
    for k in b["keys"].values():
        with gone():
            g.call("DeleteKey", {"id": k["id"]})
    del l.buckets[name]
    l.released[name] = {"owner": r["owner"], "at": int(time.time())}
    l.released = l.all["released"] = {k: v for k, v in l.released.items() if time.time() < v["at"] + HELD}
    l.save()
    return {"name": name, "objects": (have or {}).get("objects") or 0, "bytes": (have or {}).get("bytes") or 0}


def key_row(r, bucket, name, k):
    return {"bucket": bucket, "name": name, "access": k["access"], "access_key_id": k["id"], "site": r["site"]}


def key_list(r, l, _):
    if r.get("bucket"):
        l.of(r["owner"], r["bucket"], "bucket")
    return {"rows": [key_row(r, n, kn, k) for n, b in sorted(l.buckets.items()) if b["owner"] == r["owner"] and r.get("bucket") in ("", None, n)
                     for kn, k in sorted(b["keys"].items())]}


def key_create(r, l, g):
    b, name = l.of(r["owner"], r["bucket"], "bucket"), r["name"]
    if not KEY.fullmatch(name):
        raise No("name", "invalid", "a key's name is 1 to 20 lower-case letters, digits and dashes, a letter first")
    if r["access"] not in ACCESS:
        raise No("access", "invalid", f"{r['access']} is not read_write or read_only")
    if name in b["keys"]:
        raise No("name", "taken", f"{r['bucket']} has a key {name} already: its secret was given when it was made, and is not kept", 73)
    if len(b["keys"]) >= KEYS:
        raise No("name", "quota", f"a bucket has {KEYS} keys at most")
    if not b.get("id") or b.get("removing"):
        raise No("bucket", "pending", f"{r['bucket']} is being removed" if b.get("removing") else f"{r['bucket']} was not made to its end: create it again")
    made = g.call("CreateKey", body={"name": f"{r['owner']}/{r['bucket']}/{name}"})
    try:
        g.call("AllowBucketKey", body={"bucketId": b["id"], "accessKeyId": made["accessKeyId"], "permissions": ACCESS[r["access"]]})
        b["keys"][name] = {"id": made["accessKeyId"], "access": r["access"], "created": int(time.time())}
        l.save()
    except BaseException:
        with contextlib.suppress(Refused, OSError, http.client.HTTPException):
            g.call("DeleteKey", {"id": made["accessKeyId"]})
        raise
    return {**key_row(r, r["bucket"], name, b["keys"][name]), "secret_access_key": made["secretAccessKey"],
            "endpoint": r["offer"]["endpoint"], "region": r["offer"]["region"]}


def key_remove(r, l, g):
    b = l.of(r["owner"], r["bucket"], "bucket")
    k = b["keys"].get(r["name"])
    if not k:
        raise No("name", "unknown", f"{r['bucket']} has no key {r['name']}")
    if not r.get("dry"):
        with gone():
            g.call("DeleteKey", {"id": k["id"]})
        del b["keys"][r["name"]]
        l.save()
    return key_row(r, r["bucket"], r["name"], k)


def test(r, l, g):
    checks = []
    for name, b in sorted(l.buckets.items()):
        if b["owner"] != r["owner"]:
            continue
        odd, have = [], g.info(name)
        if not b.get("id"):
            odd.append("not made to its end (ctm bucket create again)")
        elif b.get("removing"):
            odd.append("not removed to its end (ctm bucket remove --force again)")
        elif not have:
            odd.append("not there")
        else:
            want = wanted(b)
            if have["id"] != b["id"]:
                odd.append("another bucket has its name")
            if (have.get("quotas") or {}).get("maxSize") != want["quotas"]["maxSize"]:
                odd.append("its size is not as set")
            if bool(have.get("websiteAccess")) != b["public"]:
                odd.append(f"it is {'public' if have.get('websiteAccess') else 'private'}")
            if [x.get("AllowedOrigin") for x in have.get("corsRules") or []] != [x["AllowedOrigin"] for x in want["corsRules"]]:
                odd.append("its origins are not as set")
            theirs = {k["accessKeyId"]: k["permissions"] for k in have.get("keys") or []}
            for kn, k in b["keys"].items():
                p = theirs.pop(k["id"], None) or {}
                if any(bool(p.get(x)) != v for x, v in {**ACCESS[k["access"]], "owner": False}.items()):
                    odd.append(f"the key {kn} may not do what it should, or more")
            if any(any(p.values()) for p in theirs.values()):
                odd.append("a key ctm does not know may use it")
        checks.append([f"bucket {name}", "failed" if odd else "ok",
                       "; ".join(odd) or f"{'public' if b['public'] else 'private'}, {b['max_size']}G at most, {len(b['keys'])} keys"])
    return {"checks": checks}


def pool(r, l, _):
    o, total = r["offer"], r["offer"]["limit"] // GIB
    free = max(total - sum(b["max_size"] for b in l.buckets.values()), 0)
    return {"total": f"{total}G", "free": f"{free}G", "region": o.get("region"), "endpoint": o.get("endpoint"), "certificate": o.get("certificate")}


ASKED = {"pool": pool, "list": rows, "create": create, "update": update, "remove": remove, "key-list": key_list, "key-create": key_create,
         "key-remove": key_remove, "test": test}


def main(what, r):
    offer = r.get("offer")
    if not offer and what not in ("list", "key-list"):
        raise No("site", "unavailable", f"{r['site']} has no storage")
    with List(r["list"], what not in ("pool", "list", "key-list", "test"), r["site"]) as l:
        g = None
        if offer and what not in ("pool", "key-list"):
            if what == "list":
                with contextlib.suppress(No):
                    g = Garage(offer)
            else:
                g = Garage(offer)
        return ASKED[what](r, l, g)


if __name__ == "__main__":
    if sys.argv[1] == "copy":
        sys.exit(copy(*sys.argv[2:]))
    try:
        answer, rc = main(sys.argv[1], json.load(sys.stdin)), 0
    except No as e:
        answer, rc = {"error": e.said}, 1
    except Refused as e:
        answer, rc = {"error": {"field": "site", "code": "refused", "why": f"the storage refused it: {e}", "exit": 1}}, 1
    except (OSError, http.client.HTTPException, ET.ParseError) as e:
        answer, rc = {"error": {"field": "site", "code": "unconfirmed", "why": f"the storage did not answer: {e}", "exit": 1}}, 1
    print(json.dumps(answer | {"warnings": WARNINGS}))
    sys.exit(rc)
