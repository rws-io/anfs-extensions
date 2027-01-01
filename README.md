# anfs-extensions (rws)

rws's public anfs source: the packages it publishes (cim, the cloud infrastructure manager, and pikvm, which it drives), for anyone to install. It is
`rws-io/anfs-extensions`, the standard name of an organisation's public package repository (talc,
anfs-xd0jk); rws's private `.anfs` holds the organisation itself (its spaces, its people), never
what is published here. Its resources are `rws/<name>` (an address names the organisation, never
the source), cloned at `~/.local/share/anfs/sources/rws/extensions`.

```
packages/<name>/     ppm: package.yml, home/ (linked into $HOME), install.sh, tests/
containers/<name>/   pcm: compose.yml, container.yml, .env.schema
stacks/<name>/       stm: stack.yml (resources installed together)
releases/<name>/     vrm: release.yml (what a release is made of)
docs/home-lab.md     the guide: a home lab, from nothing to a site cim converges
```

## Install

```sh
anfs source create rws/extensions anfs-extensions   # until anfs knows the name by itself
anfs source pull rws/extensions
ppm install rws/<name>
```

These packages build on anfs's own (`anfs/<name>`, from anfs-io's sources, which every machine
has): a dependency resolves in its dependent's organisation or a lower one, so a package here may
depend on anfs's, never the other way.

| Package | What it is |
| --- | --- |
| [cloud-infrastructure-manager](packages/cloud-infrastructure-manager/README.md) | A site's cloud, from its metal to its services, converged in layers (cim) |
| [ctm-doors](packages/ctm-doors/README.md) | ctm's doors on other hosts, each as a socket here, over ssh |
| pikvm | Maintenance commands for a PiKVM over ssh (pikvm) |

| Container | What it is |
| --- | --- |
| [console](containers/console/README.md) | RWS's console, tenants and their VMs over ctm, for one network |
| [powerdns](containers/powerdns/README.md) | a DNS server of zones that programs make, each client with a token for its own |

| Stack | What it is |
| --- | --- |
| cim-lab | cim and what a lab site runs on |
