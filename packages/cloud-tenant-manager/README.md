# cloud-tenant-manager (ctm)

What a cluster's tenants have on it: for each a pool, a network and its instances, made by OpenTofu
from two small files. ctm runs on the site's host (Linux), beside cim, learns the site from `cim cluster
offer` and has its public addresses by `cim network address`: nothing else of cim's is read.

    ctm create lab/acme --site lab --ssh-key ~/.ssh/id_ed25519.pub
    ctm image list --site lab
    ctm instance create acme web1 --image debian-13 --cores 1 --memory 512M --disk 10G --tenant-keys
    ctm plan acme        # the quota, the site's offer, OpenTofu's plan, its id; changes nothing
    ctm apply acme       # the same plan, a question, then that plan
    ctm instance list acme; ctm instance show acme web1
    ctm instance down acme web1; ctm instance up acme web1; ctm instance restart acme web1
    ctm instance attach acme web1    # its serial console; Ctrl-] leaves
    ctm instance update acme web1 --cores 2 --disk 20G    # in the file; the next apply does it
    ctm instance remove acme web1    # out of the file; the next apply destroys it
    ctm security-group create acme web --rule tcp:443:0.0.0.0/0
    ctm instance update acme web1 --security-group web    # at once
    ctm public-address create acme www; ctm public-address connect acme www web1    # at once
    ctm public-address list acme; ctm public-address-pool list --site lab
    ctm update acme --cores 4 --memory 4G --public-addresses 2
    ctm test acme        # what runs, against the files and the quota
    ctm destroy acme     # all of it, for good; its name is typed to confirm
    ctm list; ctm show acme; ctm validate

## A tenant's files

In `ANFS_CTM_TENANTS_DIR` (infra's `tenants/`: `ctm config set ANFS_CTM_TENANTS_DIR=...`),
`<env>/<tenant>/tenant.yml`, which the operator keeps, and a `<site>.yml` for each site.

```yaml
# lab/acme/tenant.yml
name: acme
number: 1                  # 1 to 254: its own for good, the same at every site
sites: [lab]
quota: {instances: 2, cores: 2, memory: 1G, disk: 20G, public_addresses: 1, storage: 10G, images: 5}   # at each of its sites
ssh_keys: ["ssh-ed25519 AAAA... op"]   # optional: for the instances that take them
```

```yaml
# lab/acme/lab.yml
instances:
  web1: {image: debian-13, cores: 1, memory: 512M, disk: 10G}
quota: {instances: 4, cores: 8, memory: 8G, disk: 80G}   # optional: this site's own
```

The quota holds at each site by itself: instances at one do not count at another. A site's own
`quota:` takes the place of `tenant.yml`'s there, its first four numbers all said. `public_addresses`, the
static ones, `storage`, its buckets together, and `images`, those of its own, may be left out: `tenant.yml`'s then, or 1, 10G and 5. Over it is refused with
the site's name and the numbers, before any site is asked.

An instance is numbers, not a size's name. `image` is one the site offers, or its name without the
date: the newest then. A newer image later rebuilds nothing; another name in the file rebuilds the
instance, and the plan says its disk is lost. `networks: {default: {dns: [..]}}` names other
resolvers than `ANFS_CTM_DNS`'s (public ones: a tenant does not reach the site's). At a site whose offer says
`dns.resolver: gateway`, where the routers know the tenants' domains, it is the network's gateway that a new instance asks. An instance
keeps the resolvers it was made with, whatever is said later: another is its owner's to put in, inside it.

`ctm instance create` writes an instance into the site's file and nothing in the cluster. Its
comments and other entries stay; blank lines may go. What `ctm validate` refuses, the quota
included, is refused, and nothing is written. Who logs in is said there, one way at least:
`--ssh-public-key`, a key of its own; `--tenant-keys`, the keys in `tenant.yml`; or a login at its
console. The file has it as `ssh_public_key` and `tenant_keys` (not said, as in files of before
0.6.0: true), and so have `list` and `show`.

**Keys are put in as an instance is made, and that is all ctm does with them.** Changed later, the
instance's or the tenant's, they are for the next one made: no plan has them, nothing restarts. On one
that runs, change them inside, in `~/.ssh/authorized_keys`. One made again from another image is new,
and gets today's.

`ctm instance list` has a status for each: `running` or `stopped`, asked of Proxmox then with
ctm's token; `pending`, in the file and not made (or not there any more); `unknown`, when the
cluster could not be asked, and a warning says why. Beside it is its state, what the file says:
`running`, `stopped`, or `removed`: out of the file, and there until an apply.

`ctm instance remove` takes an instance's own lines out of the file, no comment beside them, and
does nothing in the cluster: `ctm plan` says its disk is lost, and `ctm apply` destroys it. Its
name is not given to a new one before that.

`ctm update` changes the quota and the keys in the files. A quota below what they use is refused.
With `--site` it is that site's own quota, written whole; to go back to `tenant.yml`'s, take the
site's out by hand. The keys given are all there are to be (`--no-keys`: none, refused while an
instance has no other way in), for the instances made from then on. Neither waits for an apply.

## Cores, memory, a larger disk

`ctm instance update` changes them in the site's file, as `create` writes there, and the next apply
does it. The plan's row is `update`; the VM and its disk stay, and no other VM is touched. What the
provider (0.123.1) does:

| | A VM that runs | One that is shut down |
|---|---|---|
| cores, memory | its power is **cut**, and it is started | changed, stays down |
| a larger disk alone | grows as it runs, no restart | grown, stays down |
| both | power cut, disk grown, started | changed and grown, stays down |

- **The power is cut**, not the button pressed: the images have no guest agent, and without one the
  provider asks a guest nothing, so one that does not react is no different. For a clean stop:
  `ctm instance down`, `update`, `ctm apply`, `ctm instance up`.
- **The guest takes a larger disk at its start.** Debian's cloud image grows its root partition and
  filesystem at every boot (cloud-init's `growpart` and `resizefs`): after a disk alone,
  `ctm instance restart`.
- **A disk does not shrink.** One smaller than the last apply made it is refused; until an apply, what
  the file said before is taken back. After an apply that failed the plan tells, by the disk itself.
- One not made yet is made with the new numbers, a smaller disk too; one taken out is refused.

A plan that would make an instance again, its disk lost, is refused unless its image's name changed
(or its tenant's number, or its making had failed), and so is one with a smaller disk (`sh/rows.py`).

## Public addresses

Where a site has a public block (cim's `public_block`), an instance has at most one public address. The
site's routers translate it both ways (1:1 NAT), so the instance knows nothing of it and is never
restarted for it. `ctm help public` is the user's page, `ctm help public-door` the methods'.

- **Dynamic**: given by itself to a new instance, unless `--no-public-address`. It goes back on `down` and when
  the instance is removed, a restart keeps it, `up` gives one again.
- **Static**: the tenant's, up to its quota, until it gives it back. `connect` puts it on an instance, running or
  not; the instance's dynamic one goes back in the same step. `disconnect` gives it a dynamic one again.
- **Security groups**: the tenant's named rules, given to instances. With none, all is closed.

```yaml
# lab/acme/lab.yml
instances:
  web1: {image: debian-13, cores: 1, memory: 512M, disk: 10G, public_address: true, security_groups: [web]}
security_groups:
  web:
    - {protocol: tcp, port: 443, from: [0.0.0.0/0]}
public_addresses:
  www: {address: 172.31.1.164, instance: web1}
```

`public_address` not said is none: an instance of before 0.7.0 has none until it is asked for, and its
plan shows no change. A site with no block, or a cim before 0.18.0, is as it was: `create` writes nothing of it,
and cim is not asked again.

`sh/public.py` is all of it: what the files want, what cim says is so, the steps between. cim has the
list of who has what, under its lock; ctm asks with the tenant's name as the owner, so a tenant can name none
but its own. An instance's dynamic one is `dynamic-<instance>` there.

**The order.** What goes is closed before an instance is destroyed, as its private address is another's next;
what comes is taken before anything is made, so an empty pool is said then; it is opened after the
instance is made. `public.pending`, in ctm's state, is there from the first change until the last one is
confirmed: a run that ends in between, or a router that did not answer, leaves the tenant `failed`, and the
next apply gives the routers all of it again.

A guest that shuts itself down keeps its dynamic address: ctm sees only what it did itself. A new
tenant has no leg on the router yet, so its instances are made without an address, and the first apply after the
leg gives it. An instance made again from another image is closed meanwhile and keeps its address.

## Buckets

Storage with S3's protocol, where the site's NAS has it (cim's `buckets:`, the offer's `buckets`). `ctm help
storage` is the user's page and the methods'. A bucket is `https://<bucket>.<the site's domain for storage>`; what
uses it has a key of that bucket's alone.

    ctm bucket create acme acme-uploads --max-size 5G --cors-origin https://app.example.com
    ctm bucket-key create acme acme-uploads app    # the secret is shown once
    ctm bucket update acme acme-site --public; ctm bucket list acme

- **Buckets are not in the tenant's files**, and no apply makes or removes one. A bucket is data: a line gone
  from a file, or a file from an old commit, must not be a bucket gone. The site's list in ctm's state,
  `sites/<site>/buckets.json` (0600), has them: whose each name is, its settings, its keys' IDs. Garage knows no
  tenants, so **back the list up** with the rest of the state.
- **A name is one tenant's among all.** `taken` does not say whose. A removed one is held for its tenant for 30
  days (`HELD`), so that no other gets what old links still ask for.
- **Sizes count whole**, in the quota (`storage`, 10G when not said) and against what the site has for
  all: what is given out is there. Garage refuses a write past a bucket's size.
- **A secret is in one answer and nowhere else**: not in ctm's state, a log or a later answer. ctm's token at
  Garage cannot ask for it.
- `ctm test` compares each bucket with the list: its size, who reads it, its origins, its keys' rights.
  `ctm bucket update` puts back what was changed by hand.
- The list is the only record of whose a bucket is. After each change a copy goes to the NAS, where the host mounts its
  share for snapshots (`/mnt/nas/snapshots/ctm/<site>/`, the last 10; `ANFS_CTM_SNAPSHOTS` is another directory). One that
  fails is a warning. `ctm help storage` has how to put it back.
- A tenant with buckets is not destroyed. A bucket with objects is not removed without `--force`.

`sh/buckets.py` is all of it. The list is written before Garage is asked, so a run that ends in between leaves the
bucket `pending`, its tenant's: `create` again ends it.

## DNS

A tenant's own names, answered on the site's network: where the offer has `dns` (below). `ctm help dns` is the
user's page and the methods'.

    ctm dns-grant create acme acme.example.com     # the operator: acme may have zones in it
    ctm dns-zone create acme acme.example.com      # from here on acme's own, on the door too
    ctm dns-record create acme acme.example.com www A --value 192.0.2.10
    dig @<the offer's server> www.acme.example.com

- **A grant is a line of `tenant.yml`** (`domains: [acme.example.com]`), the operator's, never on the door. It is
  refused when it is not under one of the site's `parents`, when it meets a `reserved` name or another tenant's domain
  (one is the other, or is in it), and when the public DNS has the name: our answer would hide it on our own network.
- **A zone is at the server, and the server says whose it is**: its account is `<site>/<environment>/<tenant>`. ctm keeps no list.
  Several sites' ctms may use one server; a name taken at one is taken at all, by the same tenant's too: at each site it is another
  owner. The server has to know each site's token by the site's own name (the proxy's clients). Zones do not nest.
- A tenant that asks for a zone it may not have is told one thing, whether the name is reserved, another's or nobody's.
- **A record is a name and a type, with all its values**: A, AAAA, CNAME, MX, SRV, TXT; TTL 30 to 86400, else 300; `@` the
  zone itself, `*` a wildcard. What is typed is read and written anew before the server has it.
- Limits: 20 zones a tenant, 500 records a zone, 20 values a record.
- A tenant with zones is not destroyed, nor a domain with zones taken back. `ctm test` asks the server each zone's serial, and
  compares it with the API's.

`sh/dns.py` is all of it. The server is PowerDNS Authoritative (5.0 or later), reached through a proxy that gives ctm a token of
its own, TLS, and the API's zones alone; its key never leaves it. The offer's `dns`, and `cim cluster offer --only dns`:

    dns:
      ok: true
      api: https://192.0.2.53:8443
      token_file: /path/to/token         # 0600, this host's
      certificate: /path/to/ca.pem       # the CA that signed the proxy's
      server: 192.0.2.53                 # where names are answered; port: 53
      nameservers: [ns.example.com]
      catalog: ""                        # a catalog zone, when a second server follows it
      parents: [example.com]             # a tenant's domain is under one of them
      reserved: [infra.example.com]      # never given, nor what is in it, nor what it is in

## When it is done

An apply that made, started or restarted an instance, `up` and `restart` end when the instance answers, so that
what comes next can log in. There is no guest agent in the images, and no way from the site's host to a tenant's
network, so ctm looks at what its rights show: the serial console, until it asks for a login. Debian does
that once cloud-init has put the keys in, as ssh starts. After 120 seconds it says "made, not answering yet",
and nothing has failed. One without an ssh key is not waited for. What was made is recorded before the wait.

**A new instance upgrades nothing at its first boot** (Proxmox's `ciupgrade: 0`; its own default has cloud-init
upgrade every package then, minutes with dpkg locked). The image keeps itself up to date: Debian's
has `unattended-upgrades`, run daily between 06:00 and 07:00 UTC, and `apt-daily`, which fetches the package
lists twice a day at a random time. Either can meet an install, on a new instance rarely, so what installs by itself
waits for the lock: `apt-get -o DPkg::Lock::Timeout=300 install ...`. An instance made before ctm 0.7.2 has done
its first boot and is not touched.

## Shut down, started

`ctm instance down` presses the guest's power button (ACPI), by Proxmox's API and ctm's token, and
waits 90 seconds. The images have no guest agent, so nothing else can be asked. A guest that does
not react runs on, and the command fails and says so; `--force` cuts the power. Once it is off the
site's file says so (`web1: {.., state: stopped}`), and Proxmox is told not to start it with its
node, so the next `ctm apply` has nothing to do and leaves it down. `up` is the reverse, and what an
instance is when no state is written. A stopped one counts in the quota.

**The guest comes first, then the file.** The file changes only when Proxmox says the guest is as
asked. When Proxmox refuses, or the guest does not react, the file is as it was, and the failure
says how the guest is. When the answer is lost ctm looks at the guest once more; when that fails too it says that
the outcome is not known, and the file is as it was. A ctm killed in between, or a guest that goes
down after the 90 seconds, leaves the file saying `running`: `ctm instance list` shows the status
and the state side by side, `ctm test` fails on it, `ctm plan` says it is started, and an apply
starts it. Nothing is written that was not seen.

`state: stopped` written by hand is the next apply's to do, and it does it by cutting the power, as
the plan says.

Only a VM in the tenant's own pool, with an ID of its own number, is touched (`sh/own.py`'s rule).

## At its console

For when ssh does not reach an instance: `ctm instance attach acme web1` is its serial console, as
at its keyboard, with no network needed in it. It is Proxmox's own (`termproxy` and its websocket),
opened with ctm's token, for a VM of the tenant's own pool and number alone, which has to run. It
takes no lock of the tenant's. An instance has one: another that is opened ends the one before, which says
so. The console has no size of its own: a guest shows 80 by 24 until told otherwise
there (`stty cols 120 rows 40`).

**It needs `VM.Console`**, which cim's role `ctm-vms` has since cim 0.17.5: run `cim cluster apply` on
the site with that one. Before it ctm says so and opens nothing.

It asks for a login, and an instance has no password unless it was made with one:

    openssl passwd -6 | ctm instance create acme web1 ... --console-user rob --console-password-hash -

`rob` takes the place of the image's own user (`debian`): the instance's ssh keys go to `rob`. ssh takes no
password, as without it. ctm sees the hash alone, sha512-crypt's (`$6$`), which Proxmox passes on
as it is; `root` is refused. In the site's file:

```yaml
  web1: {image: debian-13, cores: 1, memory: 512M, disk: 10G, console: {user: rob, password_hash: "$6$..."}}
```

- **The hash is a secret**: whoever has it can try passwords on it at leisure. ctm writes a file that has one
  0600; it is also in ctm's state and in OpenTofu's plan (0600), and is masked in what OpenTofu
  prints. **git keeps no 0600**: a tenants' repository with one in it is as secret as the hash.
  On the command line it is seen by who may list this host's processes while ctm runs.
- **It is for a new instance.** ctm has no command to change it. Written by hand for one that exists, the
  next apply cuts its power and starts it, and cloud-init makes the new user; the old one stays inside.

anfs's log says which console was opened, for whom, when and for how long, never what was typed or
shown.

## A plan's id

`ctm plan` ends with its plan's id, and `ctm apply --plan <id>` does what that plan said or
nothing: it makes the plan again, under the tenant's lock, and ends with 75 when the files, the
site's offer, ctm's state or what OpenTofu would change is not what it was. The id is a hash of
those: nothing is kept for it, and it does not expire. 75 is also another ctm at
work on the tenant. With `--json`, and so over the API, the error's `code` says which: `stale` (plan
again) or `locked` (ask again).

An apply whose output is piped goes on when the reader has gone. `ctm show` says `applying` while
it runs, then `ok` or `failed`.

## The numbers

The site's number is the second octet of the range it offers, a /16 (`10.43.0.0/16`: 43). For
tenant 1 there:

| | |
|---|---|
| pool | `ctm/acme` |
| network | VNet `t430011`, VNI 430011, `10.43.1.0/24`, gateway `10.43.1.1` |
| router | `.1` is shared, `.2` its first member; `.2` to `.9` are kept for it |
| instance nn | VM `4300101`, `10.43.1.11`; nn is kept while the instance is in the file |

A tenant's number is refused when another tenant has it or had it (`numbers` in ctm's state). A
VNet, a VNI, a pool or a VM ID that is in Proxmox already is refused before the apply, as far as
ctm's token sees. Address and keys are Proxmox's cloud-init fields: no snippet, no DHCP.

## The router's leg

A tenant's way out is the site's router, cim's. `ctm plan` and `ctm apply` print the line to add to
the router entry's `legs:` in the site's `network.yml`:

    - {name: acme, bridge: t430011, cidr: 10.43.1.0/24, vip: 1, first: 2}

Add it after `ctm apply` (the network has to be there), and **take it out before `ctm destroy`**: a
router whose leg has no network does not start, and it is every tenant's. ctm cannot see the
router, so it says so and asks; it does not check.

## What it may do

ctm uses `ctm@pve!ctm`, the token cim makes for it, and no other: pools under `ctm/`, the offered
zone, the offered storages. It has no right to users, nodes or anything of cim's, so a tenant has no
Proxmox account: a tenant's people log in to instances, by ssh, and never to Proxmox. The token is
read from the file the offer names and is in OpenTofu's environment alone; it is masked in what
OpenTofu prints.

That token may change every tenant's things, so ctm checks each plan before it is shown: a pool, a
network, a subnet or a VM ID in it that is not of this tenant's name and number is refused, named,
and nothing is applied (`sh/own.py`). `ctm destroy` too.

The apply of the network is the cluster's (`PUT /cluster/sdn`): it applies whatever else is
pending in SDN with it.

State is local and the operator's alone (0600, directories 0700), in
`~/.local/state/anfs/tools/ctm/sites/<site>/<env>/<tenant>/`. **It is the only record of what
exists**: back it up. An apply that stops part way is taken up by the next one; a guest Proxmox
made and OpenTofu did not record is refused by name, and is removed by hand.

## A tenant's own images

    ctm image create acme web-base --instance web1
    ctm instance create acme web2 --image web-base --cores 1 --memory 512M --disk 10G --tenant-keys

`ctm image create` saves an instance as an image of that tenant's, as an AMI is one; `ctm help images` is the
user's page: what is taken out of it and what is not. The work is cim's (`cim cluster image create`, its
README has each step): ctm's token has no right to read a disk or to write an image, and gets none. ctm looks the
instance up in the tenant's own file and state, checks that its number and pool are the tenant's, and passes cim
the tenant's name, the VM's ID and the image's name; cim's node checks the pool again. Nobody passes a
VM's ID or a volume to ctm.

The files on the NAS are the record: ctm keeps none. An own image is in the offer with its owner, apart from
the site's, and another tenant's is not looked at: its name answers as one that nobody has. An instance keeps
what it was made from, so that removing the image changes nothing of it. `ctm destroy` refuses while the tenant
has images there.

`ctm show` has how many of the quota there are as they were when the site was last asked, and says when: a web
page waits for it, and the site takes a second or two to answer. ctm keeps that number in its cache
(`sites/<site>/images`) whenever `ctm image list` or `create` asks; it is not used after an hour, nor from the
moment ctm begins to save or remove an image, and the entry is left out then. Nothing but `ctm show` reads it: a
quota is checked, and an image removed, by what cim says at that time. In the same way the lists ask cim for
what they need alone (`cim cluster offer --only api`, `--only images`), a plan and an apply for the whole.

## The door

Every command of ctm's is a method of the toolkit API on this host (`anfs rpc`:
`ctm.instance.list`). For a program, such as a web app, there is a door in front of it: a socket
that takes these and refuses everything else, with nothing run.

    ctm.tenant.list, show, create, update, plan, apply, test
    ctm.instance.list, show, create, update, remove, down, up, restart
    ctm.instance.attach                  a stream (ctm help door)
    ctm.image.list, show, create, remove
    ctm.public_address.list, create, connect, disconnect, remove
    ctm.public_address_pool.list
    ctm.storage_pool.list
    ctm.bucket.list, show, create, update, remove
    ctm.bucket_key.list, create, remove
    ctm.dns_zone.list, show, create, remove
    ctm.dns_record.list, show, create, update, remove
    ctm.security_group.list, create, update, remove
    rpc.discover, anfs.version.show      what an SDK asks first; ctm's part alone

Installing ctm does not open it. `ctm door up` does, as a service of yours that is there after a
boot too (`ctm-door.service`); `ctm door down` closes it, and so does removing the package; an
apply that is running goes on. `ctm door status` says where it is and whether it answers.

**Whoever can open the socket acts as you, on every tenant**: it does not know its callers. It is
`$XDG_RUNTIME_DIR/anfs/sockets/ctm.sock`, 0600 in a directory 0700, and listens to no network;
reach it from another host by ssh (`ctm help door`; for a program, a key that may only join the door, 0.9.0, and
[`ctm-doors`](../ctm-doors/README.md) at its end). The program in front of it says which user may
see which tenant. A new tenant's key is its text there, `ssh_public_key`: `ssh_key`, a
file of this host's, is refused. An instance's own is `ssh_public_key` too.

Each request is one method and plain values, written again by the door before `anfs rpc` has it;
which values a method takes is ctm's declaration. 16 calls run at once; the next is told busy
(`-32003`). `sh/door.py` is all of it.

`ctm.instance.attach` is no call but a stream: once it has answered `{"open": true}` its connection is
the console's, until either side closes it or nothing was typed for 15 minutes; 8 are open at once,
beside the 16 calls. A door that is open while ctm is upgraded goes on as it was: `ctm door up` opens
the new one.

## Tests

`tests/linux/run` in the bench (its head has the podman line), never on macOS: `bats`, `tofu`,
`validate`. `tests/ctm.bats` uses stand-ins for cim, OpenTofu and Proxmox's API.
`tests/power.bats` is an instance shut down, started and taken out.
`tests/size.bats` is an instance's cores, memory and disk changed, and its own key.
`tests/console.bats` is a login at the console, and the console on a terminal and by the door.
`tests/answers.bats` is the wait until an instance answers.
`tests/public.bats` is public addresses and security groups, with cim's own `sh/public.py` behind the stand-in
(`tests/fake-cim.py`), and checks after each run that no router sent to an instance that was not there.
`tests/buckets.bats` is buckets and keys, with a stand-in for Garage (`tests/fake-garage.py`); `tests/dns.bats` is zones
and records, with one for PowerDNS and the public resolvers (`tests/fake-pdns.py`).
`tests/provider.bats` runs the real OpenTofu and provider against the stand-in API, which refuses
what ctm's rights, as documented, do not allow; it needs the network. `tests/made-by-0.4.0` is what
that ctm left (files, state, VMs), which a later one has to plan no change for. `tests/app.bats` is what a
program needs of ctm, `tests/door.bats` the door, with core's own `anfs rpc` behind it. The bench needs a newer yq than its 4.52.4 (4.55.1 works): core's
kinds register does not read with it, and then `-h` and `validate` end without a word.

Only a cluster proves the rest: a public address from outside (cim's part, tried in its own bench), the provider with the real token, an instance's live status, that an
image reacts to its power button, that a disk grows under a running guest and its filesystem at its
next start, what cloud-init does with an instance's keys and
with a console's user, the console itself (Proxmox's websocket, and a second one on the same VM), the
door under the host's systemd, and tenants kept apart (`ctm help
isolation`: ctm's token cannot run anything inside a guest, so those drills are by hand).
