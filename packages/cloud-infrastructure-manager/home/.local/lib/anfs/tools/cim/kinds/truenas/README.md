# truenas (a service kind)

A TrueNAS (25.04 or later; the lab's is 27.0, stack's `images/truenas`) adopted through its own
API, the middleware's JSON-RPC 2.0 over a WebSocket (`wss://<address>/api/current`): its pool, a
dataset and NFS share per share (open to the storage network alone), and each share as the
cluster's Proxmox storage. A kind that is a playbook (`playbook.yml`; cim's `sh/play.sh`), not an
OpenTofu module: there is no provider for TrueNAS's current API. `truenas.py` speaks it with
Python's standard library (cim's venv, nothing added), as anfs/pmm-installers' `truenas.py`
speaks the installer's.

```yaml
# services.yml
nas:
  kind: truenas
  address: 10.40.0.20              # its API and web UI (or its name in hosts.yml); port: 443
  admin:
    user: truenas_admin
    password_file: ~/.local/state/anfs/tools/pmm/installs/truenas/admin-password
  storage_address: 10.41.0.20      # its leg on the storage network, a static alias
  # mgmt: static | dhcp            # unset: either, while it is at address (a DHCP reservation)
  # mac, storage_mac: its ports' MACs (default: hosts.yml's mac_address and storage_mac)
  pool: {name: tank, layout: mirror, disks: [tank1, tank2]}   # by serial (pmm's: the disk's name) or name
  shares:                          # the default: these two
    backups: {content: [backup]}
    iso: {content: [iso]}
    # a share that is not a Proxmox storage, open to the site host alone, written as its account:
    # snapshots: {storage: false, networks: [10.41.0.1/32], mapall: {uid: 1000, gid: 1000, name: node2-snap}}
```

| Step | What | Once it is so |
|---|---|---|
| the key | first contact logs in as `admin.user` with the password in `admin.password_file` (0600 or 0400, else refused), makes the API key `cim-<site>-<entry>` and keeps it in `~/.local/state/anfs/tools/cim/sites/<site>/secrets/services/<entry>/api-key` (0600, the directory 0700); the NAS's certificate is pinned beside it (`cert-sha256`) | every run logs in with the key alone; the password file is not read again (it may go). A key the NAS no longer takes: the next apply makes one through the password |
| the interfaces | each port by its MAC: the entry's `mac` and `storage_mac`, else the NAS's `mac_address` and `storage_mac` in hosts.yml (else mgmt is the port the API answers on, storage the one other physical port). mgmt as `mgmt:` declares it: `static` (`address/<lan_cidr's prefix>`), `dhcp`, or unset: either, while it is at `address` (a DHCP reservation is as declared). Storage: `storage_address/<storage_cidr's prefix>`, a static alias, DHCP off (TrueNAS takes DHCP on one interface only). A NAS with no port configured (as installed) runs DHCP on all of them and stops it on those left out once one is: mgmt is then written down with the storage port. Ports that differ: `interface.update` each, `interface.commit` with a 60 s rollback, `interface.checkin` (from the address again when the commit cut the connection). Then the default route and DNS, the site's `lan_gateway` and `lan_dns` (`network.configuration.update`); with DHCP on mgmt the lease's are compared: DNS set when they differ, a gateway that differs a note | |
| the pool | `pool.create` (a job), `layout` of `disks`, only when the pool is missing and never from a disk another pool or the boot pool has | never changed or destroyed |
| the system dataset | TrueNAS's own (statistics, copies of its settings, Samba's and NFS's state) on the pool, not on the disk it boots from (`systemdataset.update`, a job) | `/var/log` and the audit log stay on the boot disk: TrueNAS has no setting for them |
| the shares | `<pool>/<share>` (`pool.dataset.create`), its NFS share: `networks: [storage_cidr]` (or the share's `networks:`), root mapped to root (Proxmox writes as root), enabled | a difference is put back; a share no longer declared is kept, and said |
| a share's writer | `storage: false` and `mapall: {uid, gid, name}`: the group `name` (`gid`) and the user `name` (`uid`, that group, no password, `/usr/sbin/nologin`) made when missing (`group.create`, `user.create`); the dataset theirs, mode 0750 (`filesystem.setperm`); every client user mapped to them (`mapall_user`, `mapall_group`; no `maproot`) | a user or group of that name with another id, or the id held by another name, is refused (cim renumbers nothing); the user's primary group and a password put back |
| NFS | bound to `storage_address`, started at boot, running (`service.control START`; on 25.04, which has none, `service.start`) | |
| the cluster's storage | through the first member in `cluster.yml`: `pvesm add nfs <entry>-<share> --server <storage_address> --export /mnt/<pool>/<share> --content <content>` (storage.cfg is the cluster's) | `content` set when it differs; a storage of that name that is another type, server or export is refused (pvesm cannot change those) |

**Disk images** (`images:` on a share whose content is `import`): what VMs' disks are made from
(`import_from`), readable from every node, which a template on one node's local ZFS is not.

```yaml
    images:
      content: [import]
      images:
        debian-13-20261217:
          url: https://cloud.debian.org/images/cloud/trixie/20261217-2695/debian-13-genericcloud-amd64-20261217-2695.qcow2
          checksum: "sha512:<128 hex digits>"   # or sha256:, as its publisher gives it
```

Each is downloaded once, by the first member, into `<entry>-<share>:import/<name>.qcow2` (Proxmox's
download-url, which checks the checksum). `.qcow2`, `.raw` and `.vmdk`; an `.img` is taken as qcow2.
What a name holds is never replaced, so a newer image is a new name; one no longer declared is kept.

**A share that is not a Proxmox storage** (`storage: false`): no `pvesm add`, no `content`. The
hosts layer mounts it (hosts.yml's `nfs_mounts: {/mnt/nas/snapshots: nas/snapshots}`, cim's
`roles/nfs_mounts`: NFSv4, rpcbind masked), e.g. pcm-openbao's snapshots on the site host. Its
writer is the client's uid: a rootless podman container's root is its account's (1000 on node2),
so `mapall: {uid: 1000, gid: 1000, name: node2-snap}`. A share made by hand the same way (the
user, group, dataset and its owner and mode, the NFS share's networks and mapall) plans no change.

## Buckets

Storage for tenants with S3's protocol, on the NAS itself (`buckets.py`): Garage behind HAProxy, one
custom app named `buckets`. A tenant reaches a bucket at `https://<bucket>.<domain>`; ctm makes the
buckets and the keys.

```yaml
    buckets:
      domain: storage.sin.example.com   # a bucket is <bucket>.<domain>
      region: sin                       # what clients sign with
      limit: 100G                       # all buckets together (G or T)
      # certificate: /path/site.pem     # for <domain> and *.<domain>: its chain and key in one file, 0600
      # port: 8443                      # https, the buckets
      # admin_port: 8444                # https, Garage's admin API
      # admin_from: [10.40.0.1/32]      # who reaches it; default: this host, as the NAS sees it
      # apps_range: 10.244.0.0/16       # the apps' own addresses on the NAS, a /24 per app
      # snapshots: 7                    # days a daily snapshot is kept; 0: none
```

| Step | What | Once it is so |
|---|---|---|
| the apps | `docker.update`: the address range and the pool in one call. TrueNAS's default range is 172.17.0.0/12, which takes in 172.31.x.x: a site on such addresses would lose its way to them | apps on another pool are refused, never moved. A range changed later restarts every app on the NAS |
| the dataset | `<pool>/buckets`: `limit` for the buckets (refquota), half as much again for its snapshots (quota); owned by 568, mode 700; a snapshot a day | never removed; a limit more than the pool holds is refused |
| the app | `app.create`, both images by digest, without capabilities, limited in memory and processes. Garage has no port on the NAS. HAProxy ends TLS and sends a GET or HEAD without a signature to Garage's website port, which answers for a public bucket only | a difference is put back (`app.update`): both containers are made again, some seconds without storage. So is a new certificate |
| the secrets | made by cim, kept in the entry's secrets directory (0600). Lost: read back from the app | |
| ctm's token | makes and removes buckets and keys; cannot read a key's secret again, nor make a token. `buckets-ctm-token` | one that is lost or refused is made anew, the old one removed |

- **The certificate.** Without `certificate:` the buckets have one of cim's own, in
  `secrets/services/<entry>/public/buckets-admin.crt`: clients have to be given it. The admin port always
  has that one. After a renewal run `cim service apply <entry>`; `test` fails 14 days before the end.
- **`cim service test`** makes a bucket and a key with ctm's token, writes, reads and removes an
  object, checks that it is refused without a key, and removes them.
- **The offer** (`cim cluster offer`) has it as `buckets`.
- **The way in** from outside the site (port 443 on an address of the site's) is the routers'.
- Proven on TrueNAS 27.0.1 (2027-01-01): made, stopped and started again, a certificate changed, the
  NAS restarted: the objects were there and the app came back by itself. 25.04's calls are the same by
  its source, not tried.
- One NAS, one copy: the buckets are as safe as its pool. Snapshots are on that pool too.

`cim service plan nas` is the playbook's check run: it logs in (the password, before the key) and
reads, and each step it would take is a line. `apply` takes them; `test` (`cim_verify=true`)
fails on any step not so, and checks each storage active on every member
(`pvesh get /nodes/<m>/storage/<id>/status`). `cim service show nas --json` publishes the address,
the API, the version, the pool and the shares with their storages.

Never in an output or a log: the password, the key. **Production** reads the admin's credential
from the vault, not a file (anfs-92t8); until then `password_file` is the lab's way.

**Destroy** is refused: the datasets hold the backups and ISOs. To take it out: remove the
storages (`pvesm remove nas-backups nas-iso`), then the shares and datasets in TrueNAS's UI, then
the entry.

**Not proven on a real TrueNAS yet** (tests: a fake middleware, `tests/fake-truenas.py`): the
method names and shapes are 27.0's documented API (api.truenas.com/v27.0); the first lab run is
the proof, the interfaces' `interface.update` payloads above all. The lab's NAS as node2 left it
(enp0s3 DHCP at 10.40.0.20, enp0s4 static 10.41.0.20) is as declared: no change.
