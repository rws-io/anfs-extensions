# rws-io/anfs-extensions

rws's public anfs source (README.md): the packages rws publishes. It is rws's: worked on only
by rws's spaces (rws/technical), its items in rws's document store, never another organisation's (a
space works only in its organisation's repositories: summit, anfs-kb17o). Work another
organisation needs here reaches rws as a report or a request, never as commits.

- **Layout and rules** are anfs's (anfs-io/system's AGENTS.md: packages, layering, hooks, declared
  software, "Writing a tool"); this repository follows them as anfs's own extensions do.
- **Addresses**: `rws/<name>`; a dependency on anfs's is `anfs/<name>` (or bare, resolving here
  first, then lower); nothing of anfs's may depend on a package here.
- **Public**: no secret, host, address or personal detail is ever committed: secrets are fnox
  references, a machine's values its own `*.local.env`.
- **Tests**: a package's own, `bats packages/<name>/tests </dev/null`, in a temp HOME; a tool's
  `anfs tool validate <package>`.
- **History**: split from anfs-io/stack with its history (git filter-repo, 2026-12-30, talc
  anfs-xd0jk); earlier commits name anfs's items (`Dsm-Item: anfs-...`).

## Lists

The keys of cim's and pikvm's lists and objects (`--json`), as anfs's lists are (anfs-io/system's AGENTS.md, "Lists and --json"):

| Command | Keys |
| --- | --- |
| `cim site list` | `site`, `status` (`ok`, `no inventory`, `no name in site.yml`), `current` (`true` for the site a command works on when none is named), `name`, `lan`, `dir` |
| `cim device list` | `device` (a defined device's name; a discovered one's address), `status` (`discovered`, `defined`, `present`, `prepared`, `enrolled`), `next` (the command that takes it on, in full; `-`: unmanaged, or a host), `role`, `os`, `mac`, `ip`, `target`, `vendor`, `entry` (the network or service entry that put it on the LAN; `--json` only, with `vendor`) |
| `cim network list`, `cim service list` | `entry`, `status` (`pending`, `ok`, `changed`, `failed`, `invalid`), `next`, `kind`, `applied` (its last passing apply), `detail`, `dir` (its run directory; `--json` only, with `detail`) |
| `cim network address list` | `address`, `status` (`free`, `held`: its owner's, for no VM, `attached`, `closed`: its VM's address is in no leg of its owner's), `kind` (its pool, `dynamic` or `static`; none where the site does not split its block), `owner` (a leg of the router's entry), `name`, `to` (the VM's private address), `open` (a list: `<protocol>/<port><-<networks>`) |
| `cim host list` | `host`, `status` (`enrolled`, `ok`, `changed`, `failed`, `missing`), `next` (the command, in full), `role`, `os`, `target`, `updated` (its last passing update; ISO 8601, UTC), `mac`, `current`, `storage` (`--json` only, the last three) |
| `cim setup` | `item` (`uv`, `tofu`, `nmap`, `yq`, `ssh-keygen`, `ssh-agent`, `venv`, `collections`, `plugins`), `status` (`ok`, `missing`, `wrong`, `made`, `updated`, `installed`, `not made`; with `-n`: `would be made`, `would be updated`, `would be installed`), `detail` |
| `cim site show --json`, `cim site key --json` | one object: `site show`: `site`, `name`, `from` (why it is the site, in words: `--site`, the directory, `ANFS_CIM_SITE`, the only site), `dir`, `conf`, `inventory`, `hosts`, `state`, `data`, `discovered` (null: none yet), `discovered_age`, `key_source` (`env`, `file`, `none`), `key` (the fingerprint), `key_authorized`, `agent`, `playbook` (the line to run one by hand), `outputs` (`network`, `services`: what each applied entry publishes); `site key`: `site`, `source`, `file`, `key`, `authorized`, `keys` (how many the site allows) |
| `pikvm msd list` | `image`, `size` |
| `pikvm msd reset --json` | the plan shape's rows (`item` `<host>:msd`, `change` `run`), then `{"result":{"host","reset"}}`; refused (`skip` `refused`, exit 1) while an image is connected |
| `pikvm upgrade -n --json`, `--check` | the plan shape's rows: a package each (`item` the package, `change` `update`, `detail` `<installed> -> <newer>`), then `<host>` `run` (pikvm-update and the reboot); `<host>` `keep` when it is up to date. `-n` reads the package lists as they are, `--check` refreshes them first |
| `pikvm status --json` | one object: `host`, `hostname`, `model`, `platform`, `kvmd`, `kvmd_state`, `ustreamer`, `updater`, `msd_auth` (`root`, `no root`: `msd setup` adds it, `unsupported`: kvmd too old, `unknown`: `kvmd -m` failed), `uptime`, `temp` (°C), `root` (`ro`, `rw`), `root_used`, `root_free`, `msd_used`, `msd_free` (null: no msd storage mounted), `address` (comma-separated), `addresses` (a list: its items). lib/anfs/detail.sh: the text on stdout, `Name:` the host |
