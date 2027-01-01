# powerdns

PowerDNS Authoritative for zones that programs make and change, by its HTTP API: a DNS server for a private network, on one
address of a host. It answers for its own zones and for nothing else, so it is nobody's resolver: a resolver forwards it
the domains it has.

| Service | What it does |
|---|---|
| `server` | answers names (UDP and TCP), its zones in SQLite; its API on a socket, for the proxy |
| `proxy` | the API by TLS: HAProxy, a token for each client, and `guard.lua` |
| `copies` | a copy of the zones whenever they have changed |

## Who may change what

PowerDNS has one key, which may do everything. It stays in the server's state. A **client** (a site, a program) has a token of its own,
known here by its sha256 alone (`POWERDNS_CLIENTS`), so no secret is in the settings and none has to be sent here. With it a client:

- reads every zone, and has nothing else of the API: no settings, keys or metadata;
- makes, changes and removes the zones whose account is `<client>/...`, and no other's;
- makes no zone in another client's, nor one around it: the server would answer from the inner one.

What is refused says 403; the server away, 503. A client taken off the list is out at the next `pcm up`; the server is not touched by it.

## First start

On a Linux host with rootless Podman 5 or later:

1. A certificate, one that the clients are given to trust, here for ten years:

   ```sh
   d=<the resource's data (pcm show powerdns)>/certificate; mkdir -p -m 700 "$d"; umask 077
   openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj /CN=powerdns -addext subjectAltName=IP:192.0.2.14 \
     -addext keyUsage=critical,digitalSignature,keyCertSign -keyout "$d/key" -out "$d/crt"
   cat "$d/crt" "$d/key" > "$d/certificate.pem"; mv "$d/crt" ~/powerdns-ca.pem; rm "$d/key"
   ```

2. For each client, on its own machine: `(umask 077; openssl rand -hex 32 > token)`, and its digest:
   `tr -d '\n' < token | sha256sum`.
3. `~/.config/anfs/tools/pcm/containers/powerdns/local.env`:

   ```sh
   POWERDNS_ADDRESS=192.0.2.14
   POWERDNS_PORT=53
   POWERDNS_NAMESERVER=ns.example.com
   POWERDNS_CLIENTS=east=<digest>,west=<digest>
   POWERDNS_COPIES_DIR=/mnt/nas/powerdns
   ```

4. Port 53 needs `net.ipv4.ip_unprivileged_port_start` at 53 or below.
5. `pcm up rws/powerdns`.

cim's `pcm-powerdns` kind does all of it, on a site's host.

## Its data

- **`data/pdns.sqlite3`** is the zones and whose each one is. Losing it loses them: nothing else has them.
- **Copies**: each `POWERDNS_COPIES_MINUTES` the sidecar looks, and makes a copy when the zones have changed; the last `POWERDNS_COPIES_KEEP`
  stay. The newest's time is when it last looked. One now: `pcm exec rws/powerdns -s copies -- python3 -IB /powerdns/powerdns-pcm copy`;
  whether the newest is whole: the same with `check`.
- **Restoring one**: `pcm down rws/powerdns`; the copy in `data/pdns.sqlite3`'s place, without the `-wal` and `-shm` beside it; `pcm up`.
- **`state/api-key`** is made anew when it is gone; the clients notice nothing.

## At a boot, beside another name server

`podman-restart.service` starts it, with every container that is `restart: always`. Nothing of pcm runs then, so none of pcm's checks do.

- **Another server of port 53 on the host** is no matter, in either order, as long as it has an address of its own: dnsmasq
  with `bind-interfaces` and `listen-address`, in the host's network or published. One on every address (`0.0.0.0`) clashes
  with it.
- **The host's own programs** reach it as others do, from any of the host's addresses: in the containers is an address of their own
  (`compose.yml`, `network_mode`), and none of the host's.
- **Its own address has to be on the host** before the service starts: put it in the network's lasting settings. Where it is
  not there, podman says `Cannot assign requested address`, starts the others, and does not try this one again: `pcm up rws/powerdns`.

## Another version

The images are by digest, an index with amd64 and arm64. A new minor of PowerDNS may want its tables changed: its upgrade notes say so, and a copy is made first.
`bats containers/powerdns/tests` runs the three for real on the machine's own architecture.

## Not shared

SQLite instead of the shared postgres: names have to be answered when nothing else on the host runs. No `memory:` in container.yml: it would
be a limit too, and a kernel without the memory controller starts no container with one.
