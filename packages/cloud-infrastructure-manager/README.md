# cloud-infrastructure-manager (cim)

What a site's cloud *is*: its metal, its hosts, its cluster, its network and its services,
converged in layers from one site directory. The design is backplane's `docs/cim.md`; the build
plan `docs/cim-plan.md`; the Ansible and boot-media detail `docs/cim-hosts.md`, the router and
telemetry `docs/cim-network.md` and `docs/cim-services.md`.

## A site

A directory with a `site.yml`, in `$ANFS_CIM_SITES_DIR` (`cim site create <site>` makes one, from
`~/.local/lib/anfs/tools/cim/skel/site/`, with its key). `ANFS_CIM_SITES_DIR` defaults to `~/.config/anfs/tools/cim/sites`
(`$XDG_CONFIG_HOME/anfs/tools/cim/sites`), made by the first `cim site create`; set it to keep the sites
elsewhere (`cim config set ANFS_CIM_SITES_DIR=~/lab/cim`).

Why CONFIG, not a data directory: a site is what the person declares (the hosts, the cluster, the
network; each site a git repo of its own), and core's "Where files go" puts what the person
declares under `$XDG_CONFIG_HOME/anfs/tools/<tool>`, like pmm's `machines/` and pcm's `containers/`. What
cim learns or makes for a site is not in it: its records, discovery and logs are STATE
(`~/.local/state/anfs/tools/cim/sites/<site>/`), and its key is DATA (`~/.local/share/anfs/tools/cim/sites/<site>/ssh/`,
unless `ANFS_CIM_SSH_PRIVATE_KEY`), so the site's repo never holds a private key.

| File | Declares | Layer (noun) |
|---|---|---|
| `site.yml` | the site: its name, cim's version, its environment (lab, staging, production), discovery's max age, the tofu backend, the API endpoint | |
| `inventory/hosts.yml`, `group_vars/` | the metal, and the site's facts (the IP plan) | `hosts` (`cim host`) |
| `cluster.yml` | its name, members, corosync links (the site's networks), qdevice, the guests' replication and HA, what tenants get (`tenants:`) | `cluster` (`cim cluster`) |
| `network.yml` | one entry per top-level key, naming its kind (`router: {kind: router, ...}`) | `network` (`cim network`) |
| `services.yml` | the same, for the services (`telemetry: {kind: pcm-telemetry, host: node2}`, `openbao: {kind: pcm-openbao, ...}`, `dns: {kind: pcm-dnsmasq, ...}`, `pxe: {kind: pcm-netboot, ...}`, `nas: {kind: truenas, ...}`) | `services` (`cim service`) |
| `ssh/authorized_keys` | the public keys the site's hosts allow | |

**The IP plan** is `ip_blocks` in `inventory/group_vars/all.yml`: per role, the LAN's last
octets `[first, last]`; `cim device define` gives a new host its role's first + its name's index
(node3 in `[100, 119]` is `.103`). `cim site create` writes the defaults (backplane .10-.19, kvm
.20-.29, nas .30-.39, routing .40-.49, interconnect .50-.59, node .100-.119, services .120-.149,
exposed .150-.199); `--ip-blocks node=10-19,backplane=1-9` changes or adds the roles it names
(`routing=` takes one out), so an existing scheme fits: blocks may not overlap each other or the
DHCP pool. After `site create`, edit `ip_blocks` by hand before defining the devices it is for; a
host defined already keeps its `target_ip` (edit that in `hosts.yml`, then `cim host apply`).

**A kind that is a playbook**: `lib/anfs/tools/cim/kinds/<kind>/playbook.yml` instead of an OpenTofu module,
for what has no provider (the NAS's API). Its run directory is `runs/<layer>/<entry>/` (`entry.json`,
`site.json`, `plan.json`, `outputs.json`) and its secrets `secrets/<layer>/<entry>/` (0700), both in
the site's state; it needs no `ANFS_CIM_PROXMOX_API_TOKEN` (it reaches the cluster through the site's
key), and `destroy` refuses it. `truenas`: `lib/anfs/tools/cim/kinds/truenas/README.md`.

**The router** is network.yml's `kind: router` (`lib/anfs/tools/cim/kinds/router/`, anfs-p6yf): stack's
`router` image (Debian 13: nftables, keepalived, FRR, dnsmasq, WireGuard; `pmm image export -c
router`) as one VM or a VRRP pair on the LAN's routing block (`.41`, `.42`, the shared `.40`), the
guests' gateway. vyos's entry shape: `members`, `nat`, `legs`, plus `firewall`, `dnsmasq`,
`wireguard`. Each member's config is rendered into cloud-init: a network-config naming the NICs by
their fixed MACs (`lan`, the uplink on the compute network; `leg1`… the guests' side), and a
user-data writing nftables.conf (input and forward policy drop, ssh from the LAN, SNAT of the
tenant supernet to `.40`, DNAT of the exposed block), the pair's keepalived.conf (unicast VRRP
on the uplink alone: one instance holds every shared address, the legs' too),
the members' upgrade timers two hours apart, and, with the site's telemetry, node_exporter (on the
LAN address) and journal-upload, which pcm-telemetry then scrapes. A change rebuilds the VM. The
image is `image.path` (a qcow2 on the site host, uploaded to each member's node through the API,
content type import), `url` or `file_id`; the disks go on the site's `guest_datastore`, else
`local-zfs`; every VM is tagged `cim` (replication, HA). `cim network test` runs its
`verify.sh`: through each node's `qm` and the guest agent, the VM running, cloud-init done, the
ruleset and forwarding, the addresses answering, a pair's keepalived and one master. FRR stays off
(EVPN later); legs are the entry's list (`cim network leg`, anfs-vkl9, later); WireGuard peers
and keys are anfs-llj7.

**Large packets** (0.20.1): a tenant's network carries less than 1500 (VXLAN), which a container on a VM does
not know (Docker's bridge is 1500), and "fragmentation needed" does not get to every server: its large
replies hung. The router lowers the mss of each TCP connection of a leg to the leg's mtu less 40, both ways
(`nftables.conf`'s chain `mss`), and raises none. A router made before is made anew once by the upgrade, the
backup first, and `cim network plan` says so; one without legs stays as it is.

**Public addresses** (0.18.0): a site whose group_vars/all.yml declares `public_block:
172.31.1.160/29` (a network the site is reached from; every address of it can be used) gives them to
its tenants' VMs, each translated one to one, both ways, by the site's router, and closed until a port
is opened. `public_host: node2` is a nested lab's host, which answers for them on its card and passes them in
(roles/public_host, the hosts layer); without it the routers are on that network and the master answers,
the block inside `ip_blocks.exposed`. A site that declares neither has nothing of it in its router's files
(`kinds/router/tests`).
- The router's rules for them are fixed, and look in sets. Declaring the block makes its members anew,
  that once, the backup first (`cim network plan` says so); after that no address and no port does.
  Taking the block out again makes them anew once more, and leaves the host's table and units.
- `cim network address allocate <owner> <name>` (the owner a leg of the router's entry), then `set
  <owner>`, all the owner has as JSON on stdin: each address's VM, and what is open on it to whom. `list`,
  `release`, `sync`. cim keeps it in the site's state (`public.json`) and gives the whole of it to each member
  over ssh (`sh/public-member.sh`): all of it or nothing, the connections of what was closed ended.
- A member that restarted has what its disk had, and leaves the shared address to its peer until cim has
  given it today's table. A systemd timer on the machine cim runs on (roles/public_sync, the backplane's
  apply: `cim-public-sync-<site>.timer`) runs `cim network address sync` every minute, in turn with your own
  commands, so that is within a minute. It needs the site's key in cim's key file: one that only fnox
  gives (`ANFS_CIM_SSH_PRIVATE_KEY`) is not there for a timer, and `cim host test` says so.
- `cim network test` of the router checks the public path as well: today's table in each router's rules and on
  its disk, the timer, the host's route and answers, an address for no VM silent, an open one answering.
- The host puts its part back by itself when its card or the lab's bridge has been down
  (`cim-public-path.service` watches the interfaces). With both restarted the first serves from its disk.
- `public_pools: {dynamic: 172.31.1.160/30, static: 172.31.1.164/30}` splits the block in two, all of it:
  `allocate` gives a static one, `--pool dynamic` the other. The routers know nothing of it.
- **The tenants' storage** (the truenas kind's `buckets:`) has one address of the block, of its static pool:
  `storage: {address: 172.31.1.167, to: 10.40.0.20}` in the router's entry. The routers send its port 443 to the
  NAS's 8443, from outside and from every tenant, and nothing else of it is answered: not the NAS's page, not the
  admin API. The NAS sees the routers' shared address as the caller. Its logs have that address for everyone: who
  asked is not known there. cim gives that address to nobody, and `list` has it
  as `site`. Like a leg it is in the members' files, so each is made anew for it, the backup first.
- One `set` that takes a VM's address away and gives it another is one change of a router's rules: the
  VM never has both, nor neither, and the connections through the old one end with it.
- The host's table is all there is between the LAN and the lab, so its network is pmm's kind `open`
  (libvirt adds no rules of its own): what comes in by the card is refused, for the host's own address in the lab too (OpenBao, DNS),
  but for the block on its way to the routers, and the lab goes out as the host. It is loaded before the network, at boot too, and works
  beside libvirt's `nat`, so an existing lab goes: declare `public_block` and `public_host`; `cim host apply
  <host>`; the network's kind to `open`, `pmm network install <network> -n`, then `-y` (its machines stop
  and start); `cim host test <host>`; `cim network apply <router>`. The other way round the lab is
  open to the LAN, and has no way out, until the host's apply.

**The site's telemetry** is one entry of services.yml, the receiver every layer sends to
(`sh/telemetry.sh`; every play gets it as `cim_telemetry`, `-e @<state>/telemetry.json`):
`pcm-telemetry`, pcm's telemetry on the site host, which cim brings up (`kinds/pcm-telemetry/README.md`),
or `telemetry`, a collector elsewhere (Proxmox's metric server through the API alone). With a
pcm-telemetry entry, the hosts layer installs Debian's `prometheus-node-exporter` and
`systemd-journal-upload` on every Debian host (`debian`, `proxmox`) and points the journal at its
VictoriaLogs; the cluster layer sets Proxmox's metric server (`cim-otlp`, OpenTelemetry to its
4318) and notification webhook (`cim-events`, to VictoriaLogs; its matcher `cim-events-all`), through
the first member, in `cim cluster plan`, checked by `cim cluster test`. Proxmox tests an OpenTelemetry
metric server's connection on create and set, even a disabled one's, and the collector listens only
once the services layer applies telemetry: until it answers from the cluster, the metric server is a
note (not a problem), and the next `cim cluster apply` makes it; the truenas kind its Graphite exporter (2003).
Its address is in the fingerprints of the Debian hosts and the cluster: moving it marks them
changed. `deployment.environment` is site.yml's `environment:` (none when it says none).

**Each Debian host resolves through the site's DNS** (`lan_dns`, `site_domain`; roles/resolvers),
set by the hosts layer before anything needs a name, the way its network expects: on a Proxmox node
Proxmox's own setting (`pvesh set /nodes/<node>/dns`), its DHCP clients told to leave resolv.conf
(a dhclient enter hook, dhcpcd's `nohook resolv.conf`); on a Debian host dhcpcd's `static
domain_name_servers` (debian-13-netinst: DHCP on every NIC), systemd-resolved's drop-in (debian-13's
cloud image), or the file when nothing manages it. The backplane (its network is its own) and a
host that is a site resolver are left, and said. `cim host plan` names the tasks that would change;
`cim host test` checks the resolvers named and a lookup of deb.debian.org. apt's refresh
(roles/apt_refresh) fails when it fails: `apt update failed: <its first error>`, or no lists
(Proxmox's enterprise repository aside).

**The site's DNS server** (0.13.0) can be cim's too: a `pcm-dnsmasq` entry in services.yml
(`dns: {kind: pcm-dnsmasq, host: node2, listen: <address>, upstream: [..]}`), pcm's dnsmasq on the
site host, bound to `listen` alone, a name in `site_domain` per host in hosts.yml, per VM a network
entry put on the LAN, per router (its shared address) and per service with an address of its own
(its entry name and `names:`), the rest forwarded to `upstream` (default: `lan_dns` as it is). Its
apply declares `net.ipv4.ip_unprivileged_port_start` through the hosts layer's
roles/unprivileged_ports (a sysctl drop-in) so rootless podman binds 53, and refuses an address
whose port another resolver holds (libvirt's dnsmasq on a pmm network's gateway), naming it.
`lan_dns` is not changed for it: once `cim service test dns` passes, with `upstream:` set
explicitly (else it would forward to itself), point the site at it, `lan_dns: [<listen>]` in
group_vars/all.yml, then `cim host plan` and `cim host apply` (and `cim network apply <router>` for
a router with `dnsmasq: true`, which forwards its legs to `lan.dns`, or as its own `dns: {servers, zones}` says:
`{servers: [9.9.9.9], zones: {example.com: 192.0.2.14}}`). With `public: {zone, blocks, services}` it also names the public addresses (`ip-172-31-1-160.compute.<zone>`) and services
(`storage.<zone>` and all under it), a zone it never forwards; `upstream: []` makes it nobody's
resolver. `kinds/pcm-dnsmasq/README.md`.

**DNS for the tenants' own domains** is two kinds: `pcm-powerdns`, the server (PowerDNS, on an address of its own, one for
several sites), and `tenant-dns`, a site's use of it: what may be given to a tenant, and the site's token, of which the
server knows the digest. `kinds/pcm-powerdns/README.md`, `kinds/tenant-dns/README.md`.

**A certificate that clients trust** (0.23.0) for a service of the site's is a `certificate` entry (`{kind:
certificate, names: [...], for: [nas]}`): from Let's Encrypt, proved by a DNS record at Cloudflare, renewed by a
timer on the machine cim runs on, which then applies the services it is for. `kinds/certificate/README.md`.

**A Debian host's NFS mounts** are declared in hosts.yml, each mount point naming a share of a
truenas entry (`nfs_mounts: {/mnt/nas/snapshots: nas/snapshots}`; or `<server>:/<export>`). cim
resolves the share (`sh/mounts.sh`: the entry's `storage_address`, `/mnt/<pool>/<share>`; every
play gets them as `cim_nfs_shares`, `-e @<state>/nfs-shares.json`, and a host's fingerprint has
its own). The hosts layer (roles/nfs_mounts) masks `rpcbind.service` and `rpcbind.socket` first
(NFSv4 needs no portmapper; nfs-common pulls rpcbind in, which listens on 0.0.0.0:111; a host whose
own `nfs-server.service` is enabled keeps it: that server does not start without it), installs
nfs-common, writes an fstab line each (`nfs4`, `_netdev,nofail,x-systemd.automount`), mounts it
and writes a file there as the host's account. `cim host test`: each mounted (nfs4, its
source) and writable, rpcbind masked, nothing listening on 111. The share is the services layer's
(the truenas kind's `storage: false`, `mapall:`): apply the NAS before the host.

**A lab on its own host** (0.20.0): when the site's nodes or its NAS are pmm's machines on the backplane itself
(a `pmm/*/pmm.yml` of the site with a machine at a node's `target_ip`, or at a truenas entry's address),
the lab comes back by itself after that machine's reboot, and goes down in good order before it. There is no
setting for it, and nothing is made on a backplane that carries no lab (`sh/lab.sh`, roles/nested_lab).
- At boot, once the host itself is up (a timer: no login waits, and a boot never hangs on it): the lab's
  networks; the services that need no NAS (DNS) and the NAS; its mounts and, beside them, the nodes; the services with files
  on the NAS (OpenBao), then podman's restart of the account's other `always` containers. Each waits for what it needs, with
  a limit; what fails holds back only what needs it.
- At shutdown the reverse: OpenBao, the mounts, the nodes (all at once, or those left would lose the quorum
  and fence themselves), the NAS, DNS. It takes as long as the slowest node, and about two and a half
  minutes at the most: pmm gives a machine 100 s.
- `cim host test <backplane>` says how the last boot went, and what did not come up; `cim host apply` of it
  tries that again, and stops nothing that runs. By hand: `systemctl status cim-lab`, `journalctl -b -u 'cim-lab*'`.
- `systemctl stop cim-lab-<step>` stops that step's machines or services for real, and a restart too.
- A machine never made (`pmm list`: defined), a service never applied and any other machine of pmm's are left as they are.

**cim's API token** is the cluster layer's, made through the first member (pveum): the user
`cim@pve` (the pve realm: no Linux account), the role `cim` on `/` for the user and the token
`cim@pve!cim` (privilege-separated, so it has only its own ACL). The role is what the router,
vyos and telemetry kinds' resources need: `VM.Allocate VM.Audit VM.Config.{CDROM,CPU,Cloudinit,Disk,HWType,Memory,Network,Options}
VM.PowerMgmt`, `VM.GuestAgent.Audit` (PVE 9; `VM.Monitor` on PVE 8), `Datastore.{AllocateSpace,AllocateTemplate,Audit}`,
`SDN.{Use,Audit}`, `Sys.{Audit,Modify}` (download-url, the metric server); derived from their
calls, not yet exercised on a real cluster (`roles/cluster/filter_plugins/apitoken.py`). A role
that differs is set back. Proxmox shows a token's secret once, when it is made: cim keeps it in
`~/.local/state/anfs/tools/cim/sites/<site>/secrets/cluster/proxmox-api-token` (0600, user@realm!name=secret),
never printed. A credential cim makes is its own and is made again on a restore: a token that
exists while cim keeps no secret for it is deleted and made again, a `-` line in `cim cluster
plan` (apply asks; a copy elsewhere stops working). The OpenTofu layers take
`ANFS_CIM_PROXMOX_API_TOKEN` from the environment first (fnox, in production), else this file, else
exit 69 naming `cim cluster apply`. `cim cluster test` checks it authenticates: a GET of
`/api2/json/version` with it, from the site host, TLS as the layers take it (site.yml's
`proxmox.insecure`).

**The services stand on the network, or on the cluster when `network.yml` declares nothing** (a
site with no router of cim's yet, the lab whose NAS is its first service): the gate passes over an
empty network, never an empty cluster. **PXE and the site's DNS come before both**: a
`pcm-netboot` service installs the nodes they are made of, and a node is `ok` only once the site's DNS, a
`pcm-dnsmasq` service, answers it; so `cim service apply <it>`, with no other kind named, needs only its host `ok`.

**A site from nothing**, then: the backplane (`cim host apply <it>`), its PXE and DNS (`cim service apply
pxe dns`), the nodes, the cluster, the network, the services. A host's mount of a share of the site's own NAS
waits, and says so, until that NAS, a service, has been applied; the host is `changed` then, and its next
apply mounts it.

The site a command works on: `--site`, else the site directory you are in, else `ANFS_CIM_SITE`
(the environment, or `cim site use <site>`, which writes it to `~/.config/anfs/tools/cim/cim.local.env`),
else the only site in `ANFS_CIM_SITES_DIR`. Every list and `cim status` name it first, on stderr
(`site sg · RJ - SG`; not in `--json`).

## Commands

| Command | What |
|---|---|
| `cim status [--json]` | every layer's STATUS, a summary, its NEXT; the one next thing to do |
| `cim plan`, `cim apply [-y]`, `cim test` | the whole site: every layer in order (apply: behind the gate, stopping at the first blocked or failed) |
| `cim site create\|list\|show\|use\|key\|agent` | the sites, the one cim uses, its key and agent |
| `cim device list\|show\|discover\|define\|prepare\|adopt\|enroll\|remove` | the metal, on its way to hosts |
| `cim host list\|show\|log\|ssh\|update` | the enrolled |
| `cim host plan\|apply\|test [HOST…]` | the hosts layer: the hosts named, else every host |
| `cim cluster show\|plan\|apply\|test` | the cluster |
| `cim cluster offer` | what the site gives a tenant operator (ctm), as JSON, each item with its `ok` |
| `cim cluster image create\|remove` | a tenant's VM saved as an image of its own (ctm asks it), and that image removed |
| `cim network list\|show\|plan\|apply\|test\|destroy [ENTRY…]` | network.yml's entries |
| `cim network address list\|allocate\|release\|set\|sync` | the site's public addresses: whose, for which VM, what is open |
| `cim service list\|show\|plan\|apply\|test\|destroy [ENTRY…]` | services.yml's entries |
| `cim media list\|add\|rm\|apply\|test\|attach\|detach` | the boot media |
| `cim kinds`, `cim setup` | the kinds network and service entries can be; this machine's toolchain |
| `cim site validate [SITE…]` | the site's files, by the rules plan and apply refuse by (static: no ssh, no records): THING RULE STATUS DETAIL |

A noun's `plan`, `apply` and `test` take its entries by name (`cim host apply node2 node3`,
`cim network apply router`); none is every entry. An unknown name is 64, listing what exists.
`show` and `destroy` take one entry (destroy: a network or service entry, confirmed by typing
its name).

The lists (`site list`, `device list`, `host list`, `network list`, `service list`, `media
list`, `kinds`, `setup`) take anfs's list flags and nothing of their own: patterns over the
first column (`cim device ls 'node*'`), a filter per column (`--status=discovered,defined,present,prepared`,
what is on its way; `--status=discovered`, what nobody declares), `--sort=`, `--columns=`. `host list` is
`HOST STATUS NEXT ROLE OS TARGET UPDATED`, with the MAC, the current and the storage address in
`--json` (and `--columns=host,mac`); it probes only the hosts the patterns and filters leave.

**NEXT** is the command to type, in full: `cim host apply bp1`, `cim device enroll kvm1`, `cim
device define <MAC> node1`, `cim cluster apply`, `cim network apply router`, `ssh-keygen -f …
-R …` (a host key that changed); `-` when nothing. A list's cell is the bare command; `show`
adds why after it, in brackets (`--json`: `next`, and `reason`).

**STATUS** of a host: `enrolled` (no apply has passed since its enroll), `ok`, `changed`,
`failed` (its last apply, verify or update failed, it is not at its target, or the key no longer
logs in), `missing`. A cluster, network or service entry: `pending` (never applied), `ok`,
`changed`, `failed`, `invalid` (an entry cim cannot make: its NEXT is `cim site validate <site>`,
which says why, with the file and line, before any plan). A passing enroll starts the host's
record afresh.

What each layer runs:

| Layer | plan | apply | test |
|---|---|---|---|
| hosts | `site.yml --check --diff -l H` (approximate) | `site.yml -l H` | `host-verify.yml -l H` |
| cluster | `cluster.yml --check --diff`: the cluster that runs on the members against `cluster.yml` (else the members against the last apply's), the guests', the telemetry's and cim's API token's lines | `cluster.yml` | `verify.yml` (with members: on each, through the key), and cim's API token authenticates; with tenants declared, each item of the offer |
| network, services | the entry's run directory in cim's cache, `tofu plan -out` (kept there) | that plan while fresh, applied there, else a new one in its run directory; an entry of several members, one member at a time (below) | the kind's `verify.sh`, if any |
| a kind that is a playbook (truenas, pcm-telemetry, pcm-openbao, pcm-dnsmasq, pcm-powerdns, tenant-dns, pcm-netboot, certificate) | its `playbook.yml --check --diff`: the lines it leaves (`plan.json`) | its run | its run with `cim_verify=true` |

**Several members** (a router pair): apply confirms the entry's whole plan, then applies it a
member at a time, in `members:` order (the backup before the master), then the rest. Each step is
its own saved plan (`-target` of that member), applied as saved, never `-auto-approve`; a step's
plan that holds anything the confirmed plan did not (the state moved since) stops the apply
there, nothing of it applied, the entry `failed`, and says what (`cim network plan <entry>` shows
the plan now). After each member, its address is waited for on ssh before the next is touched.

**Installing a node** (`cim device prepare <node>`): an unattended Debian onto its `install_disk`,
confirmed by typing its name (`-y` does instead for a node a person marked `disposable: true` in
`hosts.yml`, and for no other). With a `pcm-netboot` entry in `services.yml` it goes over PXE: the
node is armed for one install (its MAC alone is answered), boots from the network with no menu,
and is disarmed as its install starts, so a reboot goes to its disk; `--reboot` does that network
boot from here, once, on a node that answers ssh, and `--disarm` calls it off
(`kinds/pcm-netboot/README.md`). Without one, its preseed goes to the boot media, which the PiKVM
presents (Ventoy). The preseed is the same one either way (`roles/media/tasks/preseed.yml`),
but for a line of PXE's: an install that has not ended after 30 minutes reboots, as nobody is there.

**Proxmox over a node's Debian** (0.21.0, roles/proxmox): a node declared `os: proxmox` that cim installed
as Debian 13 becomes Proxmox VE in place, by `cim host apply`: Proxmox's repository without a
subscription, its kernel, a reboot, its packages, Debian's kernel removed; then its network, a
reboot; then the VMs' disk. `cim host plan <node>` names the steps, and its log what exactly. What it
follows, in `hosts.yml`:

| Key | |
| --- | --- |
| `mac_address`, `target_ip` | `vmbr0` over the card with that MAC, the MAC pinned on the bridge, at that address |
| `storage_mac` | with the site's `storage_cidr` (`storage_mtu`): that card at `storage_ip`, no gateway. Without it the node has one link. A card declared and not there is refused |
| `guest_disk` | a second disk by `/dev/disk/by-id/`, **erased, all of it**: the ZFS pool `guests`, and on it Proxmox's storage `guest_datastore` (`local-zfs`). In use (mounted, LVM, an imported pool), or the `install_disk`: refused. Left out: neither |
| `disposable: true` | nothing is changed on a node without it, nor on one in a cluster, whatever differs. With nothing to do, neither matters: a member's apply passes |

- **The network comes back by itself.** Nobody is at the node, so `cim-network-guard.service` puts the
  old network back, and reboots, when cim does not reach the node on the new one within 5 minutes
  (`proxmox_net_wait`): once live, and once more at the reboot after it. The apply then fails and says so; what was
  tried is in `/etc/network/interfaces.cim-refused`. The first reboot, into Proxmox's kernel on the old
  network, has no such way back.
- **Again changes nothing**; one that stopped half way goes on where it was. What Proxmox adds to
  `/etc/network/interfaces` beside cim's stays.
- **A Proxmox made another way** (pmm's image, its own installer) is left as it is: cim marks what it
  made (`/etc/cim/proxmox`).
- The storage link's card can come later only before the node is in a cluster.

**Adopting a node installed already** (by hand, by pmm, a cluster that runs already): `cim
device adopt <node>…` takes it as it is. Nothing is erased or reinstalled and it needs no
`install_disk` (`device list` offers `adopt` for a node at its target with none). It checks that
each node is at its `target_ip` and takes the site's key as `bootstrap_user` (root) there, then
runs enroll. Why a verb, not `prepare --adopt`: prepare is the command that erases a disk and
installs Debian, confirmed by the node's name; adopt promises the opposite, and a flag that turns
a destructive command into a harmless one is the wrong way round to read in a NEXT column or a
history. First contact is by the site's key, never a password, so the key has to be on the node
first, once:

- by hand: append the site's public key (`cim site key` names it; `ssh/authorized_keys` in the
  site holds it) to `/root/.ssh/authorized_keys`, from the node's console or an ssh you have. On
  Proxmox VE that file is `/etc/pve/priv/authorized_keys`, which the cluster shares: one append on
  a clustered node is every member's;
- in a pmm lab, from the machine pmm runs on: `pmm exec <node> -- sudo sh -c "echo '<key>' >>
  /root/.ssh/authorized_keys"`.

`cim device adopt` prints both, with the key, and exits 75 for a node that does not take it yet.

**The cluster** is `cluster.yml`: `name` (pvecm's), `members` (nodes in `hosts.yml`) and
`links`, corosync's links in order (link0 first), each one of the site's networks: `compute` (a
member's `target_ip`) or `storage` (its `.N` on `storage_cidr`); default `[compute]`. cim checks
both before any play. The plan's check run reads each member's corosync configuration
(`/etc/pve/corosync.conf`: the cluster's name, its members, each link's addresses) and compares
it with `cluster.yml` (left in `cluster/observed.json`: a plan's in `~/.cache/anfs/tools/cim/sites/<site>/`,
an apply's in `~/.local/state/anfs/tools/cim/sites/<site>/`):

| What runs | `cim cluster plan` | `cim cluster apply` |
|---|---|---|
| no member in a cluster | `+ create <name> on <first>, then join <rest>` | `pvecm create` on the first, then `pvecm add --use_ssh` on each other, one at a time |
| the declared cluster, members not in it | `~ join <member> to <name>` each | those joins |
| the declared cluster, as declared | no change (never applied: a note that apply adopts it) | records it, changes nothing |
| anything else: another name, a member it lists that `cluster.yml` does not, a link's address | `~ differs: …` per difference | refused |

cim never re-creates, renames or takes a member out of a running cluster by itself; create and
join never run on a member that has a corosync configuration. `cim cluster test` (and the end of
apply) checks on each member: quorate, the name, every declared member in it and no other, each
declared link up to every other member at its declared address (`pvecm status`,
`corosync-cfgtool -s`). Adopting the lab's `rws-lab` (pve1-3 on `mgmt` 10.40.0.0/24 and `ring`
10.41.0.0/24, link0 on ring): `name: rws-lab`, `members: [pve1, pve2, pve3]`, `links: [storage,
compute]`.

**The guests' storage** (anfs-k1ur, round 2: local ZFS on each node, Proxmox's replication and HA;
no Ceph, no guest disk on the NAS). Each node's root is ZFS already (`local-zfs`), so there is no
pool to make. `cluster.yml`:

```yaml
replication:
  schedule: "*/5"            # pvesr's calendar event, quoted; default "*/15"
  rate: 50                   # MB/s; none: no limit
  guests: [tag:cim, tag:ctm] # the default: every guest cim's kinds (each VM tagged cim) or ctm make
ha: true                     # HA for every replicated guest
```

A guest is replicated to **every other member** (one pvesr job per target, over the storage
network corosync's link0 is on), so HA can restart it on any of them from its last replica (the
writes since are lost: minutes at most, the schedule's). Which guests: `replication.guests`, a
list of `tag:<tag>`, VM IDs and names, or `all`; a guest **tagged `cim-local`** never is (the
per-guest mark: a scratch VM, one that must not move); templates are left out. `ha: true` puts
each replicated guest under ha-manager (`state started`); it needs replication (a guest on local
ZFS restarts only where its replica is). Proxmox VE 9 has no HA groups (its rules replace them):
none is made.

Through the first member of the running cluster (the cluster role's `guests.yml`): what cim makes
carries the comment `cim`, and only that is changed or taken away; a job or HA resource made by
hand is kept, and counts (a guest replicated by hand to a member needs no job of cim's there).
`cim cluster plan` shows each `+ replicate vm 100 (vyos1) from pve1 to pve2, every */5 (job
100-0)`, `+ ha vm:100`, `~` a schedule, and `-` a job or resource of cim's no longer declared (apply
asks, as for any `-`: the plan's check run runs with no terminal too). `cim cluster test` adds:
no member's replication job failing (`pvesh get /nodes/<m>/replication`), every declared guest
replicated, HA quorate with an active manager and no dead local manager. A network's or service's
VM made after that, or made anew (a router whose legs change: Proxmox takes its jobs, its HA
resource and its rule away with the old VM), gets them at the end of its own apply (`playbooks/
guests.yml`), which only makes what is missing; `cim network test` and `cim service test` fail while
something is. A VM made anew under its old ID finds the old one's disks on the other members, which
no job can copy over: they are destroyed first, only where the running VM has the same dataset, made
later and with no snapshot in common.

**A site ready for tenants** (rws-0tni): what a tenant operator, ctm, needs of the cluster before
it can put a tenant on it. A site declares it in `cluster.yml`; one that does not is as it was:

```yaml
tenants:                 # {} takes every default
  zone: tenants          # the SDN zone's name: 2 to 8 letters and digits
  storage: local-zfs     # the tenants' disks; default all.yml's guest_datastore, else local-zfs
  images: nas-images     # the storage with the images on offer (the truenas kind's); default none
  cpu: x86-64-v2-AES     # the CPU type every node has: x86-64-v2, x86-64-v2-AES, x86-64-v3, x86-64-v4
```

The tenants' range and MTU are the site's (`tenant_supernet`, `tenant_mtu` in `group_vars/all.yml`;
the MTU 50 below `lan_mtu`, VXLAN's own bytes). `cim cluster apply` then makes, each a line of
`cim cluster plan` first:

| What | How |
|---|---|
| the nodes take VXLAN (UDP 4789) from each other alone | on every member an nftables table of cim's own (`/etc/cim/vxlan.nft`, loaded at boot by `cim-vxlan.service`): it is not encrypted, and the compute network has other machines. Proxmox's firewall is left as it is. It goes by source address: a machine on that network that forges a node's address gets by |
| the nodes take nothing from a tenant's network, for themselves or to route | a tenant's VNet is a bridge on every node, and the node is on it. In the same file, a table of the bridge family: what the bridge hands up to the node is dropped (IPv4, IPv6, ARP); VM to VM, on one node or over VXLAN, never passes there. It goes by the VNet's name as ctm makes it, `t<the range's second octet>…`: `t43*` for `10.43.0.0/16`, so `tenant_supernet` is `10.<1 to 255>.0.0/16`. `cim cluster test` fails on a VNet of the zone with another name |
| the zone | one SDN zone of type VXLAN over every member's compute address, then `pvesh set /cluster/sdn` (one apply for all of SDN: what else is pending in it goes too) |
| ctm's pool and account | the pool `ctm`; `ctm@pve` and its token `ctm@pve!ctm`, privilege-separated, its secret in `secrets/cluster/ctm-api-token` (0600), never printed; a role per kind of thing, below |

| Role | On | What for |
|---|---|---|
| `ctm-vms` | `/pool/ctm`, and the pools below it | its VMs, a pool per tenant (`ctm/<tenant>`): `VM.Allocate`, `VM.Audit`, `VM.Config.*`, `VM.PowerMgmt`, `VM.Console` (their serial consoles, `ctm instance attach`; since 0.17.5), `VM.GuestAgent.Audit`, `Pool.Allocate`, `Pool.Audit` |
| `ctm-sdn` | the zone, and `/sdn` itself, not propagated | its VNets (`SDN.Allocate`, `SDN.Audit`, `SDN.Use`). Proxmox checks an apply of SDN on `/sdn` and nowhere narrower; not propagated, it gives nothing on another zone |
| `ctm-storage` | the storage | `Datastore.AllocateSpace` |
| `ctm-images` | the images' storage | `Datastore.Audit` |

Nothing on `/`, `/vms` or a node: a guest outside its pool is refused, cim's among them. The
account has these rights and no others: one given by hand (an ACL, a group) is a `-` line, taken
away. Not among them: snippets (`Datastore.Allocate` on `local`, where cim's own are).

**The offer**, `cim cluster offer`, is what ctm reads, and all it reads of cim's: `api`, `account`
(its token's id and file), `zone`, `range`, `mtu`, `cpu`, `images`, `storage`, `vxlan`, `buckets`
(storage for tenants: its endpoint, region, admin API, token file and limit), `dns` (a DNS server for their domains: its API, token
file, certificate, address, and the domains that may be given), `front_door`, each with
`ok` and, when it is not, `why`; `ok` for the whole. `images.own` is there where tenants may save images. `buckets` is `offered: false` at a site whose NAS
declares none, `dns` at one with no `tenant-dns` service, the front door until cim has one. `--only buckets` (or `dns`) asks that item alone, and Proxmox nothing; `--only images` asks Proxmox for the images and no more, `--only api` whether it answers, and has the token's id and file (the way in, for a read):
it has `only: buckets`, every other item is `asked: false` and not `ok`, and so is the whole. `cim cluster test` checks each, trying ctm's token
on every guest that is not its own (each must be refused); the images are the NAS's, a service that
comes after the cluster, so none yet is said and does not fail the cluster.

**A tenant's own images** (`tenants: {images: nas-images, own_images: true}`): `cim cluster image create
<owner> <name> --vm <id>` saves a VM of the tenant's as `ctm.<owner>.<name>.qcow2` on the images'
storage, beside the site's own, and the offer lists it as `images.own`, never among `images.images`.
Names that begin `ctm.` are these alone: give a site's image no such name. ctm's token gets no right for it:
what Proxmox asks for (`VM.Clone`, `Datastore.AllocateTemplate`) would let it copy a whole disk anywhere and
remove the site's images.

| Step | Where |
|---|---|
| the VM is in the pool `ctm/<owner>`, and its one disk is its own | its node, as root, over cim's ssh (`sh/image-node.py`) |
| shut down, `zfs snapshot`, started again | a few seconds and its boot; a VM that was stopped stays so |
| a clone of the snapshot, cleaned | in libguestfs's appliance, a VM with no network, in a systemd unit with a user of its own, that one disk, and limits on memory (1.5 GB), processor and time. The guest's file systems are never mounted on the node, and the clone shows its kernel no partitions (`volmode=dev`) |
| `qemu-img convert -c`, looked at, given its name | under a temporary name until it is whole; never over a file; no backing file, no data file |

The clone, the snapshot and the temporary file go however it ends; those of a run that was killed
(or a node that went down) with the next one on that node. One at a time on a node. `own_images` has
`cim cluster apply` install `python3-guestfs` on each node (57 packages, 75 MB, and 600 MB of cache once used),
mdadm among them, whose udev rule is masked first: it would have the node's kernel put together an array that
a guest wrote on its disk. A node with md arrays of its own is refused.

A site that stops declaring `tenants:` keeps all of this: tenants run on it. By hand, once no
VNet is left: `pvesh delete /cluster/sdn/zones/tenants`, `pvesh set /cluster/sdn`, `pveum user
delete ctm@pve`, the pool, and on each node `cim-vxlan.service` and `nft delete table`
`inet cim_vxlan`, `bridge cim_vxlan`.

**The backplane** is the machine cim runs on, a host like the others (`role: backplane`):
configured here (`ansible_connection: local`, sudo when it needs it), never by ssh. A Raspberry
Pi is `os: raspios` (cim sets its address); a machine set up by hand, such as the lab's node2 (the
gateway, `.1`, of the `mgmt` bridge pmm made), is `os: debian`, and cim leaves its network as it
is: its target is where it is.

A raspios backplane has more addresses than its `target_ip` when `hosts.yml` lists them, e.g. one a
service has to itself:

```yaml
bp1: {mac_address: "…", target_ip: 172.31.1.11, further_ips: [172.31.1.13], role: backplane, os: raspios}
```

Each is /32 unless it says its prefix (so the host goes on sending as its `target_ip`), in the LAN,
outside the DHCP pool, and nobody else's: anything else is refused before a change. `cim host apply`
puts them on its connection, and takes off what the list does not have: the plan says each, in the
run's log. That is done with `nmcli device reapply`: `target_ip` stays up, and no session drops. The
host test checks that each is there and saved, and that the host goes out as its `target_ip`. The
discovery counts them as the host's own. On any other os `further_ips` is refused.

Discovery adds the backplane (ARP never reports this machine's own MAC: its
interface's, marked `discovered_local`), and `cim device list` offers it: `cim device define
10.40.0.1 node2 --role backplane --os debian --target-ip 10.40.0.1`, then `cim device enroll
node2`. A backplane whose boot media is declared and not set up yet says `media_deferred: true` beside
`media_isos`: its hosts' checks pass over it (`cim media test` does not). A backplane with no boot media (`media_isos` in `group_vars/backplane.yml`) has none
checked.

`cim host update H…` runs `update.yml` (PiKVMs: `pikvm-update`), recorded: a pass is the host's
UPDATED, a failure its STATUS (NEXT `cim host update H`) until one passes.

**The gate:** a layer is applied only while every entry of the layer below is `ok` by its
record (applied, fingerprint unchanged, no failed run since); else 75, with the entries that
block it and their NEXT. A host's fingerprint is its entry in hosts.yml, the group_vars of `all`,
its role, its os (and `storage_network` for a node or nas), its host_vars, cim's version and its
plays and roles: any of them changed, the host is `changed`.
**One run at a time** changes a site (`~/.local/state/anfs/tools/cim/sites/<site>/run.lock`, lib/anfs's
record.sh): a second is 75, naming the first's pid; a plan takes it too. Reads (status, list,
show) take no lock and write nothing: an entry's fingerprint is made in memory, its run
directory left to the runs that hold the lock.
**A plan changes nothing** in the site's state: no record (a host with nothing to change whose
last apply was made from another fingerprint is a note: its apply records it), no discovery (an
old one is said), no host log. What it makes goes to cim's cache, `~/.cache/anfs/tools/cim/sites/<site>/`
(`ANFS_CIM_CACHE_HOME`): its run logs (`logs/runs/`), the vars files its plays get, what the
cluster's check run found (`cluster/`), and each entry's run directory it plans in
(`tofu/<layer>/<entry>/`, `runs/<layer>/<entry>/`), with the plan apply uses (`tfplan`,
`tfplan.fp`: the same `backend.hcl`, so the same state, under tofu's own state lock; a local
state's lock file and the directory it is in are tofu's). The cache is safe to remove: apply
plans again.
**Events** (lib/anfs's events.sh; `ANFS_EVENT_LOG=off` for none): `io.anfs.site.applied` (an
entry's apply passed: `fingerprint`), `io.anfs.site.failed` (`step: apply`) and
`io.anfs.site.blocked` (the gate refused a layer: `below`, `blocked_by`), subject
`<site>/<layer>[/<entry>]`, data `site`, `layer`, `entry`, `version`; into the space the site's
directory is in, else the host's log.
**--json:** a show is the object `--detail` declares (`cim site show --json`), `cim status --json`
one object; an action is JSON Lines (an item per entry or host, its notes, `next`); a plan an
item per entry (`create`, `change`, `destroy`) and the counts. **Confirmation:** without a fresh plan, apply shows the plan and asks;
`-y` does not ask; with no terminal a plan with no `-` line goes ahead, one with any is 64.
**The key** is made only by `cim site create` and `cim site key --generate`; anything else finding
none is 77.

## Logs

Every run's whole output is a run log, `~/.local/state/anfs/tools/cim/sites/<site>/logs/runs/<stamp>-<action>.log`.
Each host has its own, `logs/hosts/<host>.log`: every Ansible run that touched it (a line with
when, the command as typed and the run log; its tasks with its results only, a failure's
`[ERROR]` and `{...}` blocks with it; then `passed` or `failed` and its PLAY RECAP counts; a
check run of an apply's plan marked as one; `cim plan`'s are in its own log alone, in the cache), and a line for each step of its life that is not a play
(defined, prepared, enrolled afresh, removed; kept after its removal). `cim host log H` prints
it (`-f` follows, `--failed` the last failed run, `-n N` the last N runs); `cim host show H` of
a failed host names the failed task and its run.

## Where things are

| What | Where |
|---|---|
| The library, the commands, the Ansible, the kinds, the skeleton | `~/.local/lib/anfs/tools/cim/` (`sh/`, `sh/cmd/`, `ansible/`, `kinds/`, `skel/`) |
| Per site | `~/.local/state/anfs/tools/cim/sites/<site>/`: `discovered.yml`, `entries/<layer>/<name>.state`, `ssh/`, `logs/runs/`, `logs/hosts/`, `media/`, `tofu/<layer>/<entry>/`, `runs/<layer>/<entry>/` (a playbook kind's), `secrets/<layer>/<entry>/` (0700: the NAS's API key, Grafana's admin password and token; masked in every run of the kind), `secrets/cluster/proxmox-api-token` (0600: cim's API token), `cluster/{observed,guests,telemetry,storage,token}.json` (the check run of an apply's cluster plan), `telemetry.json`, `nfs-shares.json`, `lab.json` (for the plays) |
| What a plan makes | `~/.cache/anfs/tools/cim/sites/<site>/` (`ANFS_CIM_CACHE_HOME`): `logs/runs/`, `tofu/<layer>/<entry>/` (with the kept `tfplan`), `runs/<layer>/<entry>/`, `cluster/*.json`, `telemetry.json`, `nfs-shares.json`, `lab.json`; safe to remove |
| The site key | `~/.local/share/anfs/tools/cim/sites/<site>/ssh/id_ed25519`, unless `ANFS_CIM_SSH_PRIVATE_KEY` |
| The toolchain | `~/.local/share/anfs/tools/cim/{venv,plugins}` |
| The agent | `$XDG_RUNTIME_DIR/cim/sites/<site>/agent.sock` (a reboot clears it: `ssh <host>.<site>` then stops at once and says `cim site agent`; cim's own commands start it from the key) |
| The sites | `$ANFS_CIM_SITES_DIR`, default `~/.config/anfs/tools/cim/sites/<site>/` (each a repo of its own) |
| Settings | `~/.config/anfs/tools/cim/cim.env`: `ANFS_CIM_SITES_DIR`, `ANFS_CIM_SITE` (`cim site use`), `ANFS_CIM_AGENT_LIFETIME`, `ANFS_CIM_PYTHON`, `ANFS_CIM_UV_VERSION`; secrets from the environment, which anfs/fnox puts there (`meta.fnox.wrap`): `ANFS_CIM_SSH_PRIVATE_KEY`, `ANFS_CIM_PROXMOX_API_TOKEN` (else cim's own token, the cluster layer's) |

A record is one line per fact, `<fact> <epoch> <detail>`: `enrolled <fp>` (a host), `applied
<fp>`, `failed <run>…` (apply, verify, update: the runs whose last one failed), `verified -`,
`updated -` (a host), `members <host>...` (the cluster).

## The library, for another tool (ctm)

```bash
ANFS_CIM_LIB_HOME="${ANFS_CIM_LIB_HOME:-$HOME/.local/lib/anfs/tools/cim}"
[[ -f "$ANFS_CIM_LIB_HOME/sh/cim.sh" ]] || { echo "ctm: rws/cloud-infrastructure-manager is not installed" >&2; exit 69; }
source "$ANFS_CIM_LIB_HOME/sh/cim.sh"
```

After anfs's `paths.sh log.sh cli.sh table.sh` (and `events.sh`, `files.sh`, `record.sh` for
the events and the lock: without them, no events and no lock). Functions only, prefixed `cim_`; `sh/cim.sh`'s
header lists the files. cim's own commands are in `sh/cmd/`, which the library does not source.

## Tests

On Linux, in a container: `tests/linux/` is a pcm project (`compose.yml`, its `Containerfile`:
Debian with bats, yq, OpenTofu, pinned), the stack checkout and core's sources mounted read-only.

```
cd packages/cloud-infrastructure-manager/tests/linux
pcm run cim                                   # the bats suite, then each kind's tofu test
pcm run cim -- packages/cloud-infrastructure-manager/tests/linux/run bats -f 'site show'
pcm run cim -- packages/cloud-infrastructure-manager/tests/linux/run validate   # anfs tool validate
pcm rm cim-tests/cim                          # its containers; the image stays
```

The public addresses are tested with real packets (`tests/linux/packets/`): a nested lab in network
namespaces, its host's files made by the role, its routers' by the kind and filled by cim, in a privileged
container of its own image (cim's, with nftables, keepalived and Ansible): `pcm run packets`, about three minutes.

A lab's boot and shutdown are tested by a real systemd (`tests/linux/boot/run`, on a Linux host with podman, once
cim's image is built): one rootless container that is booted, stopped and killed, with stand-ins for pmm, pcm
and the NFS mount; about two minutes.

`podman compose run --rm cim` runs the same. On Linux without a container: `bats
packages/cloud-infrastructure-manager/tests </dev/null`, and in a kind `tofu init -backend=false
&& tofu test`.

A temp HOME with anfs's libraries as ANFS_LIB (`ANFS_TEST_LIB`, else the installed anfs's), the
agents in the test's `_CIM_RUNTIME_DIR` (the live one is refused under bats), stand-ins for ssh,
ansible-playbook, OpenTofu (through a mise stand-in), pikvm and sudo. The Ansible syntax checks
and the plays run for real (the pcm-telemetry kind against a fake pcm and `tests/fake-telemetry.py`,
the pcm-dnsmasq kind against a fake pcm and `tests/fake-dnsmasq.py`, pcm-powerdns and tenant-dns against `tests/fake-powerdns.py`,
the cluster's telemetry against `tests/fake-pvesh.py`, cim's API token against `tests/fake-pveum.py`) use `CIM_TEST_VENV`,
else `~/.local/share/anfs/tools/cim/venv`, when there is one; they run on a Mac too.
