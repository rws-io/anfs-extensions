# pcm-powerdns (a service kind)

pcm's PowerDNS (`rws/powerdns`, this source's) on a host of the site: the DNS server of the tenants' own domains, which ctm makes zones
and records in. One is enough for several sites: each has a token of its own, and changes its own tenants' zones alone. A
kind that is a playbook (`playbook.yml`; cim's `sh/play.sh`). A site uses it through its `tenant-dns` entry.

```yaml
# services.yml
tenant-names:
  kind: pcm-powerdns
  host: bp1                            # a host in hosts.yml, os debian or raspios, that runs pcm
  listen: 192.0.2.14                   # an address of the host's for this alone: hosts.yml's further_ips on a backplane
  nameserver: ns.sin.rws.example.com   # the name it goes by in the zones
  clients:                             # the tenants' environment at each site, and the sha256 of that site's token
    sin: 5e88…
    roc: 1c8a…
  copies: /mnt/nas/snapshots/dns       # on the host's NFS mount of a NAS
  # port: 53, api_port: 8443           # the defaults
```

It needs its host `ok` and nothing else: `cim service apply tenant-names` runs before the cluster and the network are.

- **Nothing else is touched.** pcm's dnsmasq (pcm-dnsmasq, pcm-netboot) keeps its own address; this one answers for the tenants' zones, refuses
  every other name, and is nobody's resolver. A site's resolver forwards it each tenant's domain.
- **No secret is in the entry.** A digest is not a token. PowerDNS's own key never leaves its container's state.
- **The certificate** is its own, made here, for `listen`, ten years. `cim service show tenant-names --json` has its public half, which each
  `tenant-dns` entry carries. It is made anew when `listen` changes, or 90 days before it ends, and the plan says so first: every site has to be given the new one.
- **Copies**: the container looks every 15 minutes, and copies the zones when they have changed. `cim service test` fails when the newest is not whole,
  was not looked at for a day, or is not on the NFS mount that `copies` names. With no `copies` they stay on the host's own disk: the plan and the test
  warn of it, and the test passes. Putting one back: the resource's README.
- A change of `clients` starts the proxy again and not the server: names are answered all the while. Another version of the resource stops
  both for some seconds.

Destroy is refused: it holds the tenants' zones. By hand: `pcm down rws/powerdns`, then the entry out.
