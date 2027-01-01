"""buckets.py: storage for tenants on a TrueNAS, S3's protocol (the truenas kind's buckets:). truenas.py
runs it after the pool and the shares, in the same connection; the standard library and openssl.

One custom app on the NAS, `buckets`, two containers pinned by digest:

  garage   Garage, the S3 server: on no port of the NAS's, reached by the proxy alone. Its data and its
           metadata (SQLite, each write flushed, a snapshot of it every 6 hours) are in one dataset
  proxy    HAProxy, https: port (8443), the buckets, each at <bucket>.<domain> or <domain>/<bucket>;
           admin_port (8444), Garage's admin API, for admin_from alone. An unsigned GET or HEAD of a
           bucket's name goes to Garage's website port, which answers for a public bucket only: Garage 2
           has no anonymous reads on its S3 port (3.0 has)

The steps, each looked at first:

  1. the apps' address range (docker.update): TrueNAS's own, 172.17.0.0/12, takes in 172.31.x.x. Set in
     the same call as the pool the apps are on, before anything has an address of it
  2. the dataset <pool>/buckets: a limit (refquota), half as much again for its snapshots (quota), the
     containers' user its owner; a snapshot a day, kept for a week
  3. the app; its secrets are made here and kept in secrets_dir, or read back from the app when they
     are not there (a site host made anew)
  4. ctm's token: Garage's calls that make and change buckets and keys, and not the one that shows a
     key's secret again
  5. verify: a bucket and a key made with ctm's token, an object written, read and removed, refused
     without a key; all of it taken out again

Never changed or taken away: a pool the apps are on that is another, the dataset, a bucket.
"""
import base64
import datetime
import hashlib
import hmac
import http.client
import ipaddress
import json
import os
import re
import secrets
import socket
import ssl
import subprocess
import time
import urllib.parse

GARAGE = "docker.io/dxflrs/garage:v2.6.0@sha256:4b5a318fc9fe2fbec5d3af590eeafe05d83492e6411266fa0b9e215c20264013"
PROXY = "docker.io/library/haproxy:3.2.31-alpine@sha256:8599e41b8a250dbec0e12c70f3a824cd3e447354aacc0083c27cfbec8cd0bcf5"
APP = DATASET = "buckets"
TOKEN = "ctm"  # its name in Garage
# without GetKeyInfo (a key's secret, again), ListKeys, and every call on tokens and the cluster
SCOPE = ["AllowBucketKey", "CreateBucket", "CreateKey", "DeleteBucket", "DeleteKey", "DenyBucketKey",
         "GetBucketInfo", "ListBuckets", "UpdateBucket"]
KEYS = {"domain", "region", "limit", "port", "admin_port", "admin_from", "apps_range", "certificate", "snapshots"}
UID = 568  # TrueNAS's `apps`
UNITS = {"M": 2**20, "G": 2**30, "T": 2**40}


class Fail(Exception):
    pass


def declared(name, spec, pool, site):
    """The entry's buckets: with its defaults, checked; None when it has none."""
    if spec is None:
        return None
    where = f"{name}: buckets"
    if not isinstance(spec, dict):
        raise Fail(f"{where}: {{domain: storage.<region>.<domain>, region: <region>, limit: <size>}}")
    odd = sorted(set(spec) - KEYS)
    if odd:
        raise Fail(f"{where}.{odd[0]}: not a key cim knows ({', '.join(sorted(KEYS))})")
    domain = str(spec.get("domain") or "").lower()
    label = r"[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?"
    if not re.fullmatch(rf"{label}(\.{label})+", domain):
        raise Fail(f"{where}.domain: the name the buckets are under, as storage.sin.example.com (<bucket>.<domain>)")
    region = str(spec.get("region") or "")
    if not re.fullmatch(r"[a-z0-9]([a-z0-9-]{0,30}[a-z0-9])?", region):
        raise Fail(f"{where}.region: what clients sign with, as sin: lower-case letters, digits and dashes")
    m = re.fullmatch(r"([1-9][0-9]*)([GT])", str(spec.get("limit") or ""))
    if not m:
        raise Fail(f"{where}.limit: how much all buckets may hold together, as 20G or 1T")
    ports = []
    for key, default in (("port", 8443), ("admin_port", 8444)):
        p = spec.get(key, default)
        if isinstance(p, bool) or not isinstance(p, int) or not 1024 <= p <= 65535:
            raise Fail(f"{where}.{key}: a port from 1024 to 65535 (TrueNAS's own page has 443)")
        ports.append(p)
    if ports[0] == ports[1]:
        raise Fail(f"{where}: port and admin_port are both {ports[0]}")
    days = spec.get("snapshots", 7)
    if isinstance(days, bool) or not isinstance(days, int) or not 0 <= days <= 365:
        raise Fail(f"{where}.snapshots: for how many days a daily snapshot is kept, 0 to 365 (0: none)")
    try:
        apps = ipaddress.ip_network(str(spec.get("apps_range") or "10.244.0.0/16"))
    except ValueError as e:
        raise Fail(f"{where}.apps_range: {e}") from None
    if apps.version != 4 or apps.prefixlen > 24:
        raise Fail(f"{where}.apps_range: an IPv4 network of /24 or larger, as 10.244.0.0/16")
    for what, cidr in (("lan_cidr", (site.get("lan") or {}).get("cidr")), ("storage_cidr", (site.get("storage") or {}).get("cidr")),
                       ("tenant_supernet", site.get("tenant_supernet"))):
        if cidr and apps.overlaps(ipaddress.ip_network(str(cidr), strict=False)):
            raise Fail(f"{where}.apps_range: {apps} overlaps the site's {what} {cidr}")
    try:
        admin_from = [str(ipaddress.ip_network(str(a))) for a in spec.get("admin_from") or []]
    except ValueError as e:
        raise Fail(f"{where}.admin_from: {e}") from None
    return {"domain": domain, "region": region, "limit": int(m[1]) * UNITS[m[2]], "said_limit": m[0],
            "port": ports[0], "admin_port": ports[1], "admin_from": admin_from, "apps_range": str(apps),
            "certificate": os.path.expanduser(str(spec.get("certificate") or "")), "snapshots": days,
            "dataset": f"{pool}/{DATASET}", "path": f"/mnt/{pool}/{DATASET}"}


# --- what runs on the NAS ------------------------------------------------------------------------

def garage_toml(b):
    return f"""# Made by cim (the truenas kind's buckets:)
metadata_dir = "/var/lib/garage/meta"
data_dir = "/var/lib/garage/data"
db_engine = "sqlite"
metadata_fsync = true
data_fsync = true
metadata_auto_snapshot_interval = "6h"
replication_factor = 1
rpc_bind_addr = "127.0.0.1:3901"
rpc_public_addr = "127.0.0.1:3901"

[s3_api]
s3_region = "{b['region']}"
api_bind_addr = "0.0.0.0:3900"
root_domain = ".{b['domain']}"

[s3_web]
bind_addr = "0.0.0.0:3902"
root_domain = ".{b['domain']}"

[admin]
api_bind_addr = "0.0.0.0:3903"
metrics_require_token = true
"""


def haproxy_cfg(b):
    # the names as they come, without a port: a client at port 8443 sends it, a signature covers it
    return f"""# Made by cim (the truenas kind's buckets:)
global
  log stdout format raw local0 info
  maxconn 1000
  ssl-default-bind-options ssl-min-ver TLSv1.2

defaults
  mode http
  log global
  option dontlognull
  # never the query: a signed link's signature is in it
  log-format "%ci %ST %B %Ta %HM %[var(txn.name)] %HPO"
  timeout connect 5s
  timeout client 5m
  timeout server 5m
  timeout http-request 30s
  timeout http-keep-alive 30s

# Garage has another address after a restart: asked of Docker again, not once
resolvers docker
  nameserver dns 127.0.0.11:53
  hold valid 2s
  hold nx 2s
  hold other 2s

frontend buckets
  bind :8443 ssl crt /etc/haproxy/buckets.pem alpn h2,http/1.1
  http-request set-var(txn.name) req.hdr(host),field(1,:),lower
  acl root var(txn.name) -m str {b['domain']}
  acl bucket var(txn.name) -m end .{b['domain']}
  acl read method GET HEAD
  acl signed req.hdr(authorization) -m found
  acl signed urlp(X-Amz-Signature) -m found
  acl signed urlp(Signature) -m found
  http-request deny deny_status 421 unless root or bucket
  use_backend public if bucket read !signed
  default_backend s3

frontend admin
  bind :8444 ssl crt /etc/haproxy/admin.pem
  tcp-request connection reject unless {{ src {' '.join(b['admin_from'])} }}
  http-request set-var(txn.name) str(admin)
  http-request deny unless {{ path /health }} or {{ path_beg /v2/ }}
  default_backend admin

backend s3
  server garage garage:3900 check inter 2s resolvers docker resolve-prefer ipv4 init-addr last,libc,none

backend public
  server garage garage:3902 check inter 2s resolvers docker resolve-prefer ipv4 init-addr last,libc,none

backend admin
  server garage garage:3903 check inter 2s resolvers docker resolve-prefer ipv4 init-addr last,libc,none
"""


def compose(b, s):
    """The app, as Docker Compose has it. s: its secrets, {rpc, admin, admin_pem, pem}."""
    def config(text):
        return {"content": text.replace("$", "$$")}  # compose reads $ as a variable

    hard = {"restart": "unless-stopped", "cap_drop": ["ALL"], "security_opt": ["no-new-privileges:true"],
            "logging": {"driver": "json-file", "options": {"max-size": "10m", "max-file": "3"}}}
    return {
        "services": {
            "garage": {
                "image": GARAGE, "command": ["/garage", "server", "--single-node"], "user": f"{UID}:{UID}", "init": True,
                "environment": {"GARAGE_CONFIG_FILE": "/garage.toml", "GARAGE_RPC_SECRET": s["rpc"],
                                "GARAGE_ADMIN_TOKEN": s["admin"]},
                "configs": [{"source": "garage", "target": "/garage.toml"}],
                "volumes": [f"{b['path']}:/var/lib/garage"],
                "mem_limit": "2g", "cpus": 2, "pids_limit": 512, "stop_grace_period": "30s", **hard},
            "proxy": {
                "image": PROXY, "user": "99:99", "depends_on": ["garage"],
                "ports": [f"0.0.0.0:{b['port']}:8443/tcp", f"0.0.0.0:{b['admin_port']}:8444/tcp"],
                "configs": [{"source": "haproxy", "target": "/usr/local/etc/haproxy/haproxy.cfg"},
                            {"source": "pem", "target": "/etc/haproxy/buckets.pem"},
                            {"source": "admin_pem", "target": "/etc/haproxy/admin.pem"}],
                "mem_limit": "512m", "cpus": 2, "pids_limit": 128, **hard},
        },
        "configs": {"garage": config(garage_toml(b)), "haproxy": config(haproxy_cfg(b)),
                    "pem": config(s["pem"]), "admin_pem": config(s["admin_pem"])},
    }


def differs(have, want):
    """What of the app is not as it should be, in words; never a value (there are secrets in it)."""
    out = []
    hs, ws = have.get("services") or {}, want["services"]
    for name in sorted(set(hs) | set(ws)):
        h, w = hs.get(name) or {}, ws.get(name) or {}
        out += [f"{name}'s {k}" for k in sorted(set(h) | set(w)) if h.get(k) != w.get(k)]
    names = {"garage": "garage's configuration", "haproxy": "the proxy's configuration", "pem": "the certificate",
             "admin_pem": "the admin port's certificate"}
    hc, wc = have.get("configs") or {}, want["configs"]
    out += [names.get(k, k) for k in sorted(set(hc) | set(wc)) if hc.get(k) != wc.get(k)]
    return out


# --- certificates --------------------------------------------------------------------------------

def openssl(*args, stdin=None):
    try:
        r = subprocess.run(["openssl", *args], input=stdin, capture_output=True, text=True, check=False)
    except FileNotFoundError:
        raise Fail("openssl is not on this host: cim makes the storage's own certificate with it") from None
    return r.returncode, r.stdout, r.stderr


def own_certificate(address, domain):
    """A certificate of cim's own, its key with it (PEM): for the admin port always, and for the
    buckets until the site has one that clients know. 10 years; who uses it is given the certificate."""
    rc, out, err = openssl(
        "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256", "-nodes", "-days", "3650", "-subj", "/CN=cim buckets",
        "-addext", f"subjectAltName=IP:{address},DNS:{domain},DNS:*.{domain}", "-addext", "keyUsage=critical,digitalSignature,keyCertSign",
        "-keyout", "-", "-out", "-")
    if rc:
        raise Fail(f"openssl req: {err.strip().splitlines()[-1] if err.strip() else rc}")
    return out


def pem_parts(pem, kind):
    return "".join(x + "\n" for x in re.findall(rf"-----BEGIN {kind}-----.*?-----END {kind}-----", pem, re.S))


def covers(pem, *names):
    """Whether a certificate names all of these in its subjectAltName."""
    rc, out, _ = openssl("x509", "-noout", "-ext", "subjectAltName", stdin=pem_parts(pem, "CERTIFICATE"))
    have = {x.strip() for line in out.splitlines()[1:] for x in line.split(",")}
    return rc == 0 and all(n in have for n in names)


def lasts(pem, days):
    return openssl("x509", "-noout", "-checkend", str(days * 86400), stdin=pem_parts(pem, "CERTIFICATE"))[0] == 0


def site_certificate(path, domain):
    """The declared certificate's file, checked: the certificate, its chain and its key, PEM."""
    where = f"buckets.certificate: {path}"
    try:
        if os.stat(path).st_mode & 0o077:
            raise Fail(f"{where} is readable by others, and holds a key: chmod 600 it")
        with open(path) as f:
            pem = f.read()
    except OSError as e:
        raise Fail(f"{where}: {e.strerror}") from None
    if not pem_parts(pem, "CERTIFICATE") or not pem_parts(pem, r"(?:EC |RSA )?PRIVATE KEY"):
        raise Fail(f"{where}: the certificate, its chain and its key, all PEM, in this one file")
    if not covers(pem, f"DNS:{domain}", f"DNS:*.{domain}"):
        raise Fail(f"{where} is not for both {domain} and *.{domain}")
    if not lasts(pem, 0):
        raise Fail(f"{where} has expired")
    return pem


# --- its two addresses, spoken to from here ------------------------------------------------------

class Https(http.client.HTTPSConnection):
    """https to the NAS's address, whatever name is asked for (the site's DNS may not have it yet)."""

    def __init__(self, address, port, name, context):
        super().__init__(name, port, timeout=30, context=context)
        self.address = address

    def connect(self):
        raw = socket.create_connection((self.address, self.port), self.timeout)
        self.sock = self._context.wrap_socket(raw, server_hostname=self.host)


def ask(address, port, name, context, method, path, headers=None, body=b""):
    c = Https(address, port, name, context)
    try:
        c.request(method, path, body=body, headers=headers or {})
        r = c.getresponse()
        return r.status, r.read()
    finally:
        c.close()


def trust(*pems):
    """These certificates, each trusted as it is (a leaf too), and no authority's."""
    c = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    c.verify_flags |= 0x80000  # X509_V_FLAG_PARTIAL_CHAIN (named in Python 3.10)
    for p in pems:
        c.load_verify_locations(cadata=pem_parts(p, "CERTIFICATE"))
    return c


def sign(method, host, path, region, key, secret, body):
    """S3's signature (AWS's version 4) of a request without a query, as its headers."""
    now = datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    digest = hashlib.sha256(body).hexdigest()
    signed = {"host": host, "x-amz-content-sha256": digest, "x-amz-date": now}
    names = ";".join(signed)
    canonical = "\n".join([method, urllib.parse.quote(path), "", *(f"{k}:{v}" for k, v in signed.items()), "", names, digest])
    scope = f"{now[:8]}/{region}/s3/aws4_request"
    k = b"AWS4" + secret.encode()
    for part in scope.split("/"):
        k = hmac.new(k, part.encode(), hashlib.sha256).digest()
    text = "\n".join(["AWS4-HMAC-SHA256", now, scope, hashlib.sha256(canonical.encode()).hexdigest()])
    mac = hmac.new(k, text.encode(), hashlib.sha256).hexdigest()
    return {**{k: v for k, v in signed.items() if k != "host"}, "Host": host,
            "Authorization": f"AWS4-HMAC-SHA256 Credential={key}/{scope}, SignedHeaders={names}, Signature={mac}"}


class Admin:
    """Garage's admin API, through the proxy's admin port; its certificate is cim's own."""

    def __init__(self, address, port, pem, token, name="cim's"):
        self.address, self.port, self.context, self.token, self.name = address, port, trust(pem), token, name

    def call(self, method, params=None, body=None):
        path = f"/v2/{method}" + (f"?{urllib.parse.urlencode(params)}" if params else "")
        data = json.dumps(body).encode() if body is not None else b""
        how = "POST" if body is not None or method.startswith("Delete") else "GET"
        status, out = ask(self.address, self.port, self.address, self.context, how, path,
                          {"Authorization": f"Bearer {self.token}", "Content-Type": "application/json"}, data)
        if status != 200:
            try:
                why = json.loads(out).get("message")
            except ValueError:
                why = ""
            raise Fail(f"Garage's {method} ({self.name} token): {status} {why or ''}".rstrip())
        return json.loads(out) if out.strip() else None

    def up(self):
        try:
            return ask(self.address, self.port, self.address, self.context, "GET", "/health")[0] == 200
        except (OSError, http.client.HTTPException):
            return False


# --- the steps -----------------------------------------------------------------------------------

class Buckets:
    """The steps, on truenas.py's Run (its rpc, its lines: todo). Refuses with Fail."""

    WAIT = 180  # seconds for the app to answer after it is made or changed

    def __init__(self, run, secrets_io):
        self.run, self.b, self.d, self.rpc = run, run.d["buckets"], run.d, run.rpc
        self.read, self.write = secrets_io
        if not self.b["admin_from"]:  # this host, as the NAS sees it
            with socket.create_connection((self.d["address"], self.d["port"]), 20) as s:
                self.b["admin_from"] = [f"{s.getsockname()[0]}/32"]

    def path(self, name):
        return os.path.join(self.run.secrets_dir, name)

    def kept(self, name, what):
        return self.read(self.path(name), what) if os.path.exists(self.path(name)) else None

    def go(self):
        app = (self.rpc.call("app.query", [["name", "=", APP]]) or [None])[0]
        if app and not app.get("custom_app"):
            raise Fail(f"the NAS has an app {APP} that is not cim's")
        have = self.rpc.call("app.config", APP) if app else {}
        self.apps()
        self.dataset()
        self.app(app, have)
        self.token()
        if self.run.mode == "verify" and not self.run.problems:
            self.prove()

    # 1. the apps' range and their pool
    def apps(self):
        c = self.rpc.call("docker.config")
        pool, want = self.d["pool"], self.b["apps_range"]
        if c.get("pool") not in (None, pool):
            raise Fail(f"the NAS's apps are on the pool {c['pool']}, not {pool}: cim does not move them")
        pools = c.get("address_pools") or []
        v4 = [p for p in pools if ":" not in str(p["base"])]
        change, what = {}, []
        if [(str(p["base"]), p["size"]) for p in v4] != [(want, 24)]:
            change["address_pools"] = [{"base": want, "size": 24}] + [p for p in pools if p not in v4]
            what.append(f"addresses out of {want} (was {', '.join(str(p['base']) for p in v4) or 'none'})")
        if c.get("pool") is None:
            change["pool"] = pool
            what.append(f"on the pool {pool}")
        if change:
            self.run.todo("~", f"apps: {', '.join(what)}", lambda: self.rpc.job("docker.update", change))
        if self.run.doing or not change:
            for _ in range(30 if self.run.doing else 1):
                state = self.rpc.call("docker.status")
                if state.get("status") == "RUNNING":
                    return
                time.sleep(2 if self.run.doing else 0)
            what = f"the NAS's apps do not run: {state.get('status')} {state.get('description') or ''}".rstrip()
            if self.run.doing:
                raise Fail(what)
            (self.run.problems if self.run.mode == "verify" else self.run.notes).append(what)

    # 2. the dataset, and its snapshots
    def dataset(self):
        b = self.b
        want = {"refquota": b["limit"], "quota": b["limit"] * 3 // 2}
        have = (self.rpc.call("pool.dataset.query", [["id", "=", b["dataset"]]]) or [None])[0]
        if have is None or ((have.get("quota") or {}).get("parsed") or 0) < want["quota"]:
            pool = (self.rpc.call("pool.dataset.query", [["id", "=", self.d["pool"]]]) or [{}])[0]
            size = sum((pool.get(k) or {}).get("parsed") or 0 for k in ("used", "available"))
            if size and want["quota"] > size:
                raise Fail(f"buckets.limit: {b['said_limit']} and half as much for snapshots is more than the pool "
                           f"{self.d['pool']} holds ({size / 2**30:.1f} GiB)")
        said = f"{b['said_limit']} for the buckets, half as much again for its snapshots"
        if have is None:
            self.run.todo("+", f"dataset {b['dataset']}: at most {said}",
                          lambda: self.rpc.call("pool.dataset.create", {"name": b["dataset"], "type": "FILESYSTEM", "atime": "OFF",
                                                                        "recordsize": "1M", **want}))
        elif any(((have.get(k) or {}).get("parsed") or 0) != v for k, v in want.items()):
            self.run.todo("~", f"dataset {b['dataset']}: at most {said}",
                          lambda: self.rpc.call("pool.dataset.update", b["dataset"], want))
        try:
            st = self.rpc.call("filesystem.stat", b["path"])
        except self.run.rpc_error:
            st = {}
        if (st.get("uid"), st.get("gid"), (st.get("mode") or 0) & 0o777) != (UID, UID, 0o700):
            self.run.todo("~", f"dataset {b['dataset']}: the containers' alone ({UID}:{UID}, mode 700)",
                          lambda: self.rpc.job("filesystem.setperm", {"path": b["path"], "mode": "700", "uid": UID, "gid": UID,
                                                                      "options": {"stripacl": True}}))
        self.snapshots()

    def snapshots(self):
        b = self.b
        want = {"lifetime_value": b["snapshots"], "lifetime_unit": "DAY", "enabled": True}
        tasks = self.rpc.call("pool.snapshottask.query", [["dataset", "=", b["dataset"]]]) or []
        tasks = [t for t in tasks if str(t.get("naming_schema", "")).startswith("cim-")]
        if not b["snapshots"]:
            if tasks and tasks[0].get("enabled"):
                self.run.todo("~", f"dataset {b['dataset']}: no more daily snapshots (those there are stay)",
                              lambda: self.rpc.call("pool.snapshottask.update", tasks[0]["id"], {"enabled": False}))
        elif not tasks:
            self.run.todo("+", f"dataset {b['dataset']}: a snapshot a day, kept {b['snapshots']} days",
                          lambda: self.rpc.call("pool.snapshottask.create", {
                              "dataset": b["dataset"], "recursive": False, "naming_schema": "cim-%Y-%m-%d_%H-%M", "allow_empty": True,
                              "schedule": {"minute": "30", "hour": "3", "dom": "*", "month": "*", "dow": "*"}, **want}))
        elif any(tasks[0].get(k) != v for k, v in want.items()):
            self.run.todo("~", f"dataset {b['dataset']}: a snapshot a day, kept {b['snapshots']} days",
                          lambda: self.rpc.call("pool.snapshottask.update", tasks[0]["id"], want))

    # 3. the app
    def secrets(self, have):
        """The app's secrets: cim's files, else the app's own, else made. None: a plan or a verify of an
        app that is not there has none, and makes none."""
        env = ((have.get("services") or {}).get("garage") or {}).get("environment") or {}
        conf = (have.get("configs") or {}).get("admin_pem") or {}
        out = {}
        for key, name, theirs, new in (
                ("rpc", "buckets-rpc-secret", env.get("GARAGE_RPC_SECRET"), lambda: secrets.token_hex(32)),
                ("admin", "buckets-admin-token", env.get("GARAGE_ADMIN_TOKEN"), lambda: secrets.token_hex(32)),
                ("admin_pem", "buckets-admin.pem", (conf.get("content") or "").replace("$$", "$"),
                 lambda: own_certificate(self.d["address"], self.b["domain"]))):
            v = self.kept(name, "the storage's") or theirs
            if key == "admin_pem" and v and not covers(v, f"IP Address:{self.d['address']}", f"DNS:{self.b['domain']}"):
                v = None  # the NAS's address or the domain is another now
            if not v and self.run.doing:
                v = new()
            if not v:
                return None
            v = v.strip() + ("\n" if key == "admin_pem" else "")
            if self.run.doing and self.kept(name, "the storage's") != v.strip():
                self.write(self.path(name), v.strip())
            self.rpc.secrets += [x for x in v.splitlines() if len(x) >= 8 and not x.startswith("-----")]
            out[key] = v
        return out

    def app(self, app, have):
        b = self.b
        s = self.secrets(have)
        self.pem = site_certificate(b["certificate"], b["domain"]) if b["certificate"] else (s or {}).get("admin_pem")
        if b["certificate"] and not lasts(self.pem, 14):
            what = f"buckets.certificate: {b['certificate']} expires within 14 days"
            (self.run.problems if self.run.mode == "verify" else self.run.notes).append(what)
        if not b["certificate"]:
            self.run.notes.append("the buckets have a certificate of cim's own: clients have to be given it "
                                  "(buckets.certificate: one that they know)")
        self.s = s
        if app is None or s is None:
            if app is None:
                self.run.todo("+", f"app {APP}: Garage and its proxy, https://<bucket>.{b['domain']} on port {b['port']}, "
                                   f"the admin API on {b['admin_port']} for {', '.join(b['admin_from'])}",
                              lambda: self.make({"custom_app": True, "app_name": APP}))
            else:
                self.run.todo("~", f"app {APP}: a new certificate for the admin port", lambda: self.make(None))
            return
        want = compose(b, {**s, "pem": self.pem})
        odd = differs(have, want)
        if odd:
            self.run.todo("~", f"app {APP}: {', '.join(odd)} (its containers are made again: some seconds without it)",
                          lambda: self.make(None))
        elif app.get("state") != "RUNNING":
            self.run.todo("~", f"app {APP}: started (it is {app.get('state')})", self.start)

    def make(self, new):
        want = {"custom_compose_config": compose(self.b, {**self.s, "pem": self.pem})}
        if new:
            self.rpc.job("app.create", {**new, **want}, timeout=1200)
        else:
            self.rpc.job("app.update", APP, want, timeout=1200)
            if self.rpc.call("app.query", [["name", "=", APP]])[0].get("state") == "STOPPED":
                self.rpc.job("app.start", APP)
        self.wait()

    def start(self):
        self.rpc.job("app.start", APP)
        self.wait()

    def admin(self, token, name="cim's"):
        return Admin(self.d["address"], self.b["admin_port"], self.s["admin_pem"], token, name)

    def wait(self):
        a, end = self.admin(self.s["admin"]), time.time() + self.WAIT
        while not a.up():
            if time.time() > end:
                raise Fail(f"the app {APP} does not answer at {self.d['address']}:{self.b['admin_port']} after "
                           f"{self.WAIT} s (its logs are on the NAS's page, Apps)")
            time.sleep(2)

    # 4. ctm's token
    def token(self):
        files = (self.path("buckets-ctm-token"), os.path.join(self.run.secrets_dir, "public", "buckets-admin.crt"))
        new = f"ctm's token for the buckets, without the right to read a key's secret, kept in {files[0]} (0600)"
        if self.s is None:
            self.run.todo("+", new)
            return
        a = self.admin(self.s["admin"])
        if not a.up():
            if self.run.mode == "verify" and not self.run.problems:
                self.run.problems.append(f"the app {APP} does not answer at {self.d['address']}:{self.b['admin_port']}")
            return
        mine = self.kept("buckets-ctm-token", "ctm's token")
        if mine:
            self.rpc.secrets.append(mine)
        tokens = [t for t in a.call("ListAdminTokens") or [] if t.get("name") == TOKEN]
        ok = [t for t in tokens if mine and mine.split(".")[0] == t.get("id") and sorted(t.get("scope") or []) == SCOPE]
        if not ok:
            def make():
                made = a.call("CreateAdminToken", body={"name": TOKEN, "neverExpires": True, "scope": SCOPE})
                self.rpc.secrets.append(made["secretToken"])
                self.write(files[0], made["secretToken"])
                for t in tokens:
                    a.call("DeleteAdminToken", {"id": t["id"]})
            self.run.todo("+", new, make)
        if self.run.doing:
            os.makedirs(os.path.dirname(files[1]), mode=0o700, exist_ok=True)
            with open(files[1], "w") as f:
                f.write(pem_parts(self.s["admin_pem"], "CERTIFICATE"))

    # 5. an object in a bucket, as a tenant has it
    def prove(self):
        b = self.b
        ctm = self.admin(self.kept("buckets-ctm-token", "ctm's token"), "ctm's")
        name = f"cim-test-{secrets.token_hex(4)}"
        context = trust(self.pem)  # the one the buckets should have, and no other
        host = f"{name}.{b['domain']}:{b['port']}"
        bucket = key = None

        def s3(method, body=b"", signed=True):
            h = sign(method, host, "/object", b["region"], key["accessKeyId"], key["secretAccessKey"], body) if signed else {"Host": host}
            return ask(self.d["address"], b["port"], f"{name}.{b['domain']}", context, method, "/object", h, body)

        try:
            bucket = ctm.call("CreateBucket", body={"globalAlias": name})["id"]
            key = ctm.call("CreateKey", body={"name": name})
            self.rpc.secrets.append(key["secretAccessKey"])
            ctm.call("AllowBucketKey", body={"bucketId": bucket, "accessKeyId": key["accessKeyId"],
                                             "permissions": {"read": True, "write": True}})
            text = secrets.token_bytes(64)
            for what, want, got in (("writing an object", (200, None), s3("PUT", text)),
                                    ("reading it", (200, text), s3("GET")),
                                    ("reading it without a key", (404, None), s3("GET", signed=False)),
                                    ("writing one without a key", (403, None), s3("PUT", b"x", signed=False)),
                                    ("removing it", (204, None), s3("DELETE"))):
                if got[0] != want[0] or want[1] not in (None, got[1]):
                    self.run.problems.append(f"the buckets: {what} in a new bucket: {got[0]}, not {want[0]}")
        except (Fail, OSError, http.client.HTTPException) as e:
            self.run.problems.append(f"the buckets: {e}")
        finally:
            try:
                if bucket and key:
                    s3("DELETE")
                if bucket:
                    ctm.call("DeleteBucket", {"id": bucket})
                if key:
                    ctm.call("DeleteKey", {"id": key["accessKeyId"]})
            except (Fail, OSError, http.client.HTTPException) as e:
                self.run.problems.append(f"the buckets: the test's bucket {name} is left behind: {e}")

    def outputs(self):
        b, d = self.b, self.d
        return {"endpoint": f"https://{b['domain']}", "domain": b["domain"], "region": b["region"], "address": d["address"],
                "port": b["port"], "admin": f"https://{d['address']}:{b['admin_port']}", "limit": b["limit"],
                "token_file": self.path("buckets-ctm-token"),
                "admin_certificate": os.path.join(self.run.secrets_dir, "public", "buckets-admin.crt"),
                "certificate": "site" if b["certificate"] else "own"}
