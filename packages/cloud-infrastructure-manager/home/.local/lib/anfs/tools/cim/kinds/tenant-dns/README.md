# tenant-dns (a service kind)

The DNS that a site gives its tenants: which server, what may be given, and this site's token for it. What it publishes is the offer's `dns`
(`cim cluster offer --only dns`), which ctm goes by. The server is a `pcm-powerdns` entry, this site's or another's.

```yaml
# services.yml
tenant-dns:
  kind: tenant-dns
  server: 192.0.2.14
  nameservers: [ns.sin.rws.example.com]
  parents: [example.com]               # a tenant's domain is under one of them, never one itself
  reserved: [rws.example.com]          # nor one of these, in one, or around one
  certificate: |                       # the server's: cim service show <its entry> --json, certificate
    -----BEGIN CERTIFICATE-----
    …
  # port: 53, api: https://192.0.2.14:8443   # the defaults
```

**Joining a site**, in this order:

1. `cim service apply tenant-dns`: the site's token is made here, in the entry's secrets (0600), and stays. What it says last is the line for the
   server: `<environment>: <digest>`, the environment being the directory the site's tenants are in (ctm's `tenants/<environment>/`).
2. That line goes under the server's entry's `clients`, and `cim service apply` there.
3. The server's certificate goes in this entry, and it is applied again. `cim service test tenant-dns` then passes.

**Names inside the tenants' networks**: an instance asks the public resolvers, which know none of these domains. In this order:

1. The routers answer, each domain given to a tenant by the server: in network.yml, on the router entry, `dnsmasq: true` and
   `dns: {servers: [9.9.9.9], zones: {acme.example.com: 192.0.2.14}}`. `cim network apply` makes its members anew, one at a time.
2. `resolver: gateway` in this entry, applied: ctm gives each instance made from then on its gateway as resolver. One there is keeps what it has; its
   owner changes that inside.

**A new token**: remove the file `token` in the entry's secrets, and the three steps again. **Leaving**: the line out of `clients`.

A token changes the zones of its own environment alone, whatever ctm asks for: the server's proxy sees to it. It reads the names of all, which a site needs to
refuse a tenant what another site's tenant has.
