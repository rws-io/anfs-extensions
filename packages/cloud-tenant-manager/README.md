# cloud-tenant-manager (ctm)

What a cluster's tenants have on it: for each a pool, a network and its instances, made by OpenTofu
from two small files. ctm runs on the site's host (Linux), beside cim, and learns the site from one
command of cim's, `cim cluster offer`: nothing else of cim's is read.

    ctm create lab/acme --site lab --ssh-key ~/.ssh/id_ed25519.pub
    ctm plan acme        # the quota, the site's offer, OpenTofu's plan; changes nothing
    ctm apply acme       # the same plan, a question, then that plan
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
quota: {instances: 2, cores: 2, memory: 1G, disk: 20G}   # over all its sites
ssh_keys: ["ssh-ed25519 AAAA... op"]
```

```yaml
# lab/acme/lab.yml
instances:
  web1: {image: debian-13, cores: 1, memory: 512M, disk: 10G}
```

An instance is numbers, not a size's name. `image` is one the site offers, or its name without the
date: the newest then. A newer image later rebuilds nothing; another name in the file rebuilds the
instance, and the plan says its disk is lost. `networks: {default: {dns: [..]}}` names other
resolvers than `ANFS_CTM_DNS`'s (public ones: a tenant does not reach the site's).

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

## Tests

`tests/linux/run` in the bench (its head has the podman line), never on macOS: `bats`, `tofu`,
`validate`. `tests/ctm.bats` uses stand-ins for cim, OpenTofu and Proxmox's API.
`tests/provider.bats` runs the real OpenTofu and provider against the stand-in API, which refuses
what ctm's rights, as documented, do not allow; it needs the network. The bench needs a newer yq than its 4.52.4 (4.55.1 works): core's
kinds register does not read with it, and then `-h` and `validate` end without a word.

Only a cluster proves the rest: the provider with the real token, and tenants kept apart (`ctm help
isolation`: ctm's token cannot run anything inside a guest, so those drills are by hand).
