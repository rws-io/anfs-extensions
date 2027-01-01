# ctm-doors

ctm's door (`ctm help door`) is a unix socket on ctm's own host, and whoever can open it acts on every tenant. This package
brings the doors of other hosts here, each as a socket of yours alone, for a program that asks several ctms: RWS's console
([containers/console](../../containers/console/README.md)).

```
a program here -> ~/.local/state/anfs/tools/ctm-doors/doors/<door>.sock -> ssh, a key for that alone -> ctm's door there
```

A user service for each door (`ctm-doors-<door>.service`), there after a boot with nobody logged in, and started again
when it fails. Each connection to the socket is an ssh session of its own, inside ssh connections that are kept (eight on each, 48 in all), so calls run side by
side and a terminal's stream lasts as long as it likes. An ssh connection that says nothing for half a minute is given
up and the next one made.

## Setting one up

1. Here, a key for this door and no other use. It has no passphrase, since nobody is there to type it:

   ```sh
   ssh-keygen -t ed25519 -N '' -C 'ctm-doors: east' -f ~/.ssh/ctm-doors-east
   ```

2. On ctm's host (ctm 0.9.0 or later), as the user whose door it is, one line in `~/.ssh/authorized_keys`, with the `.pub`'s text at the end:

   ```
   restrict,from="<this host's address, as that one sees it>",command="python3 -IB <ctm's library>/sh/door.py join" ssh-ed25519 AAAA... ctm-doors: east
   ```

   ctm's library is `.local/share/anfs/extensions/.local/lib/anfs/tools/ctm` on a host `anfs setup` made, and `.local/lib/anfs/tools/ctm` where
   packages are linked into the home. Does the file end with a newline? Without one this line joins the last key and breaks it.

3. Here, `~/.config/anfs/tools/ctm-doors/east.conf`, an ssh_config with one host, named `door`. The known_hosts file has the
   host's key, compared with what that host itself says (`ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub` there):

   ```
   Host door
     HostName 192.0.2.10
     User ops
     IdentityFile ~/.ssh/ctm-doors-east
     UserKnownHostsFile ~/.ssh/ctm-doors-known_hosts
   ```

4. `ppm install rws/ctm-doors`, and again after a change of these files: it takes one that is new, changed or gone.

Does it answer:

```sh
echo '{"jsonrpc":"2.0","id":1,"method":"anfs.version.show","params":{}}' |
  socat -t 10 - UNIX:$HOME/.local/state/anfs/tools/ctm-doors/doors/east.sock
```

Nothing: `journalctl --user -u ctm-doors-east` has ssh's reason.

## What the key can do

Open ctm's door there, and so act as its user **on every tenant of that ctm**: make, change and remove VMs. That is what it is for.
Nothing else: whatever it asks sshd to run, `join` runs. No shell, no terminal, no file transfer, no forwarding of a port or of another
socket in either direction, no agent, and from no other address. `tests/doors.bats` tries each against a real sshd. (`permitopen` could not do this:
it limits ports, and a key that may forward sockets can open every socket of that user's.)

To take it back: delete its line in `authorized_keys`, and end the connections it has (`pkill -u <user> -f 'sshd-session: <user>@notty'` there
ends all without a terminal). Each door has a key of its own, so one goes without the other.

ctm's host installed anew has another host key and no such line: steps 2 and 3 again.

## Tests

`bats packages/ctm-doors/tests` on Linux, with an sshd of its own on 127.0.0.1; `ANFS_TEST_LIB` is anfs's library.
