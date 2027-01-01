# console

RWS's console: a Rails app over ctm, for tenants and their VMs, in production mode. One process for the pages and the jobs, SQLite for its data.
The image is made from the console's own repository (`bin/image` there) and is in no registry.

**It has no login.** Everyone it answers is the operator, on every tenant. So it listens on one address of the host's and answers one
private network (`CONSOLE_LAN`), by each caller's own address, and the names in `CONSOLE_NAMES` alone.

## First start

On a Linux host with rootless Podman 5 or later:

1. The image, from where it was built: `podman save localhost/rws-console:<tag> | ssh <host> podman load`.
2. The doors of ctm: [rws/ctm-doors](../../packages/ctm-doors/README.md), one for each site, named as the site is.
3. `~/.config/anfs/tools/pcm/containers/console/local.env`:

   ```sh
   CONSOLE_TAG=0123456789ab
   CONSOLE_ADDRESS=192.0.2.13
   CONSOLE_LAN=192.168.1.0/24
   CONSOLE_NAMES=console.example.com
   CONSOLE_DOORS=east,west
   CONSOLE_COPIES_DIR=/mnt/nas/console
   ```

4. Ports 80 and 443 need `net.ipv4.ip_unprivileged_port_start` at 80 or below (`sysctl`; cim sets it on a host that serves DNS or PXE).
   Otherwise `CONSOLE_HTTP_PORT` and `CONSOLE_HTTPS_PORT`.
5. `pcm up rws/console`. Its key for sessions is made at the first start (`./secret`) and kept in pcm's state.

**After a boot** `podman-restart.service`, the account's, starts it, with lingering on (`systemctl --user enable podman-restart.service`). It does
not wait for the host's addresses, and a container whose address is not there yet fails and is not tried again. So,
`~/.config/systemd/user/podman-restart.service.d/10-network-online.conf`:

```ini
[Unit]
Wants=podman-user-wait-network-online.service
After=podman-user-wait-network-online.service
```

## The network

`network_mode: pasta`, because the app has to see who calls. pasta hands on the caller's address. A bridge, which Compose makes when nothing is said,
puts an address of its own in its place for everyone, and the app then refuses everyone. Inside, 127.0.0.1 is the health check's: it gets `/up`
and nothing else, so a caller whose address was lost on the way is let in nowhere. No proxy is in front, so no header is believed.

The container has an address of its own (`compose.yml`, `network_mode`), and none of the host's. So the host itself is answered too, whatever
addresses its card has, and is a caller as any other: by the address it asks from, which has to be in `CONSOLE_LAN`. What it asks from its
own 127.0.0.1 comes in as the container's gateway's, and is refused.

## https

`CONSOLE_HTTPS=true`, and `certificate.pem` in `CONSOLE_CERTIFICATE_DIR`: the certificate, its chain and its key in one file, as cim's
certificate kind writes it. Without the file it does not start: it never falls back to http. http then sends on to https. A new file is taken up within ten minutes, once it can be read and is valid;
the app starts again for it, in seconds. Until then access keys cross the network in the clear.

## Its data

In the volume `storage`: `production.sqlite3` has the access keys (their digests) and the log of changes. ctm holds the record of tenants and VMs: losing this file
loses the keys and the log, and no VM. The queue, the cache and the websocket's database can be thrown away.

- **Copies**: the service `copies` makes one a day at `CONSOLE_COPIES_AT`, checks it and keeps the last `CONSOLE_COPIES_KEEP`, in `CONSOLE_COPIES_DIR`: a mount of another
  machine's disk. When that is away it tries again each hour. One now: `pcm exec rws/console -s copies -- bin/copies once`. Look now and then that there is one of today.
- **Another version**: load its image, change `CONSOLE_TAG`, `pcm up rws/console`. Before a version new to the data starts, it copies the database to
  `before-<its tag>.sqlite3` beside it.
- **Back to the one before**: `pcm down rws/console`, the tag before, and, only if the newer one changed the tables, that copy in
  `production.sqlite3`'s place (without its `-wal` and `-shm`), then `pcm up`.
- **Restoring a copy** is the same: stopped, the file in place, started.

One process at a time has the data: never a second container on the same volume, nor two apps with copies of one database.

## Not shared

SQLite instead of the shared postgres: the app is written for it, and its host has nothing else to keep running for it.

No `memory:` in container.yml: it would be a limit too, and a kernel without the memory controller starts no container with one. It takes about 0.5 GB.
