# cloud-tenant-manager (ctm)

What a cluster's tenants have on it: for each a pool, a network and its instances, made by OpenTofu
from two small files. ctm runs on the site's host (Linux), beside cim, and learns the site from one
command of cim's, `cim cluster offer`: nothing else of cim's is read.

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
    ctm update acme --cores 4 --memory 4G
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
quota: {instances: 2, cores: 2, memory: 1G, disk: 20G}   # at each of its sites
ssh_keys: ["ssh-ed25519 AAAA... op"]   # optional: for the instances that take them
```

```yaml
# lab/acme/lab.yml
instances:
  web1: {image: debian-13, cores: 1, memory: 512M, disk: 10G}
quota: {instances: 4, cores: 8, memory: 8G, disk: 80G}   # optional: this site's own
```

The quota holds at each site by itself: instances at one do not count at another. A site's own
`quota:` takes the place of `tenant.yml`'s there, all four of its numbers. Over it is refused with
the site's name and the numbers, before any site is asked.

An instance is numbers, not a size's name. `image` is one the site offers, or its name without the
date: the newest then. A newer image later rebuilds nothing; another name in the file rebuilds the
instance, and the plan says its disk is lost. `networks: {default: {dns: [..]}}` names other
resolvers than `ANFS_CTM_DNS`'s (public ones: a tenant does not reach the site's).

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

## The door

Every command of ctm's is a method of the toolkit API on this host (`anfs rpc`:
`ctm.instance.list`). For a program, such as a web app, there is a door in front of it: a socket
that takes these and refuses everything else, with nothing run.

    ctm.tenant.list, show, create, update, plan, apply, test
    ctm.instance.list, show, create, update, remove, down, up, restart
    ctm.instance.attach                  a stream (ctm help door)
    ctm.image.list
    rpc.discover, anfs.version.show      what an SDK asks first; ctm's part alone

Installing ctm does not open it. `ctm door up` does, as a service of yours that is there after a
boot too (`ctm-door.service`); `ctm door down` closes it, and so does removing the package; an
apply that is running goes on. `ctm door status` says where it is and whether it answers.

**Whoever can open the socket acts as you, on every tenant**: it does not know its callers. It is
`$XDG_RUNTIME_DIR/anfs/sockets/ctm.sock`, 0600 in a directory 0700, and listens to no network;
reach it from another host by ssh (`ctm help door`). The program in front of it says which user may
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
`tests/provider.bats` runs the real OpenTofu and provider against the stand-in API, which refuses
what ctm's rights, as documented, do not allow; it needs the network. `tests/made-by-0.4.0` is what
that ctm left (files, state, VMs), which a later one has to plan no change for. `tests/app.bats` is what a
program needs of ctm, `tests/door.bats` the door, with core's own `anfs rpc` behind it. The bench needs a newer yq than its 4.52.4 (4.55.1 works): core's
kinds register does not read with it, and then `-h` and `validate` end without a word.

Only a cluster proves the rest: the provider with the real token, an instance's live status, that an
image reacts to its power button, that a disk grows under a running guest and its filesystem at its
next start, what cloud-init does with an instance's keys and
with a console's user, the console itself (Proxmox's websocket, and a second one on the same VM), the
door under the host's systemd, and tenants kept apart (`ctm help
isolation`: ctm's token cannot run anything inside a guest, so those drills are by hand).
