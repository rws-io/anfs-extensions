# pcm-netboot (a service kind)

A site's PXE, on its backplane: `cim device prepare <node>` installs a node's Debian over the
network, unattended, with no menu. pcm's netboot (TFTP and HTTP, 0.2.0 or later) and dnsmasq
(proxy DHCP, 0.3.0 or later), brought up by cim through Ansible. A kind that is a playbook
(`playbook.yml`; cim's `sh/play.sh`).

```yaml
# services.yml
pxe:
  kind: pcm-netboot
  host: bp1                    # a host in hosts.yml, os raspios or debian, that runs pcm
  listen: 172.31.1.11          # its address in lan_cidr; default: the host's target_ip
  http_port: 8080              # the default
```

One per site. The service alone installs nothing: no node is answered until it is armed.

## Installing a node

```
cim device prepare node3                   # armed; then boot it from the network, once
cim device prepare node3 --erase --reboot  # it runs already: erased, and rebooted into it from here
cim device prepare node3 --disarm          # call it off
```

Each asks for the node's name, typed, before anything is armed (`--disarm` does not; a node
marked `disposable: true` in `hosts.yml` takes `-y` instead). Then:

1. **Armed**: the node's preseed (the media role's, `roles/media/tasks/preseed.yml`: the one the
   boot media carry) under a random name, its MAC in dnsmasq's `cim-pxe.hosts`, and last its boot
   script, `/cim/boot/<mac>.ipxe`.
2. The node's firmware asks DHCP. The router gives the address, as ever; dnsmasq adds the boot
   server, for an armed MAC alone. The firmware loads iPXE over TFTP; iPXE's first script loads
   the node's own; that one loads Debian's kernel, its initrd and the preseed over HTTP.
3. **Disarmed** within seconds of the preseed's fetch, by `cim-pxe.service` on the backplane.
4. The install, about which PXE knows nothing more, reboots into Debian at the node's target.

**Why the fetch disarms.** By then the node has all it needs in memory, and the installer has not
started, let alone touched the disk. So no later boot, even one that goes to the network first,
finds an install: no loop, and one confirmation is one erase. Nothing waits for the end of the
install, which a failed one would never report. The service runs on the backplane, not in the
`cim` command, so closing the terminal does not leave a node armed; arming refuses when the
service is not running. A node armed and never booted is disarmed after 2 hours. An install that
fails after the fetch is armed again with `cim device prepare`.

**An install that hangs reboots.** Nobody is at the node, so its preseed reboots it when it has not
ended after 30 minutes (`nb_reboot`, seconds), whatever it waits for; a kernel panic does after 60
seconds. Armed again before that, it installs again when the firmware goes on to the network: its
old boot entry leads nowhere once the disk is wiped. Which entry a firmware takes next is its own
(another system on another disk may come first), so look at the boot order before you erase. A
kernel that hangs without a panic is not covered.

The preseed's own guards stay: the installer stops when the machine's MAC or disk is not the
node's.

**`--reboot`**, for a node cim reaches by ssh: it finds the firmware's IPv4 PXE entry for the
node's MAC (`efibootmgr`), sets it as UEFI's `BootNext`, which the firmware uses once, and
reboots. The boot order is not changed. It is checked before the question is asked, and refused
when the node does not answer, is another machine, did not boot by UEFI, has no `efibootmgr` or no
such entry (network boot off in its BIOS). Secure Boot has to be off: Debian's kernel is started
by iPXE, with no shim.

## On the host

As the account cim reaches it as, with that account's pcm: the numbered list at the top of
`playbook.yml`. What is worth knowing:

- **dnsmasq is shared with `pcm-dnsmasq`**, one container for both. Each kind has its own file in
  `dnsmasq.d` (`cim.conf`, the DNS; `cim-pxe.conf`, this one) and touches no other; the DNS port
  in `local.env` is that kind's alone. A change to `cim-pxe.conf` restarts dnsmasq, so the DNS is
  away for that moment, which the plan says. Arming does not restart it: dnsmasq reads
  `cim-pxe.hosts` again on a SIGHUP.
- **netboot is `restart: unless-stopped`**, which podman does not start at boot;
  `cim-pxe.service` brings it up.
- Its volumes belong to the image's own user, so cim writes them through `pcm exec`, and keeps
  what is its own (the armed nodes) beside them, in `<netboot's data>/cim`.
- netboot's web UI (port 3000 by default, no password) can edit what TFTP serves. It is the
  container's, on the host's network: keep it off a LAN you do not trust.
- What HTTP serves is readable by the LAN. A preseed holds public keys and the hash of a random
  root password nobody has.

## The pinned versions

Debian's netboot kernel and initrd, and iPXE, are pinned by sha256 in `playbook.yml`. The
installer takes its modules from the mirror's current release, so after a Debian point release
with a new kernel the old pin stops at "no kernel modules were found", before any disk is
touched: set `nb_release` and the two sums to the new release's (its `images/SHA256SUMS`), then
`cim service apply`.
