#!/usr/bin/env bats
# A login at an instance's console, and the console itself: on a terminal, and as the door's stream.

bats_require_minimum_version 1.5.0
load helper
setup() { ctm_setup; F="$ANFS_CTM_TENANTS_DIR/lab/acme/lab.yml"; }
teardown() {
  [[ -z "${DOOR_PID:-}" ]] || kill "$DOOR_PID" 2>/dev/null || true
  ctm_teardown
}

VM=4300101
# openssl passwd -6 of a word
HASH='$6$rounds=5000$abcdefgh$'"$(printf 'Ab./%.0s' {1..21})zz"
FOUR='{instances: 4, cores: 4, memory: 4G, disk: 40G}'
sized=(--image debian-13 --cores 1 --memory 512M --disk 10G)
go() { run --separate-stderr "$CTM" "$@"; echo "$status: $output$stderr"; }
refused() { [ "$status" -eq "$1" ]; [ "$(yq -p=json -oy '.field + " " + .code' <<< "${stderr_lines[-1]}")" = "$2" ]; }
# the hash is in nothing that was said, nor in anfs's log or a run's
no_hash() {
  [[ "$output${stderr:-}" != *"${HASH:20}"* ]]
  local found
  found="$(grep -rlF -- "${HASH:20}" "$XDG_STATE_HOME/anfs/anfs.log" "$XDG_STATE_HOME/anfs/tools/ctm"/*log* "$XDG_CACHE_HOME" "$T/calls" "$FAKE_TOFU_LOG" 2>/dev/null | grep -v 'tfvars.json$\|tfplan$\|/model.json$' || true)"
  [[ -z "$found" ]] || { echo "the hash is in: $found"; return 1; }
}
SOCK() { printf '%s/run/anfs/sockets/ctm.sock' "$T"; }
door() {
  rpc_setup
  "$CTM" __door > "$T/door.log" 2>&1 3>&- &
  DOOR_PID=$!
  until_ok python3 -IB "$PKG/home/.local/lib/anfs/tools/ctm/sh/door.py" ask "$(SOCK)"
}
call() {
  run python3 - "$(SOCK)" "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"$1\",\"params\":${2:-{\}}}" <<'P'
import socket, sys
s = socket.socket(socket.AF_UNIX); s.settimeout(90); s.connect(sys.argv[1])
s.sendall(sys.argv[2].encode() + b"\n"); s.shutdown(socket.SHUT_WR)
while b := s.recv(65536):
    sys.stdout.write(b.decode())
P
  echo "$output"
}
fault() { jl '(.error.data | select(has("field")) | .field + " " + .code) // (.error.message | from_json | .field + " " + .code)'; }
# A program's side of a terminal, Python in $1 (T(**params) opens one). What it prints is output
app() {
  cat > "$T/app.py" <<'P'
import base64, json, os, socket, sys, time
class T:
    def __init__(self, name="web1", tenant="acme", **more):
        self.s = socket.socket(socket.AF_UNIX); self.s.settimeout(60); self.s.connect(sys.argv[1]); self.f = self.s.makefile("rb")
        self.line({"jsonrpc": "2.0", "id": 1, "method": "ctm.instance.attach", "params": {"tenant": tenant, "name": name, **more}})
        self.first, self.seen, self.end = json.loads(self.f.readline()), b"", None
    def line(self, d): self.s.sendall((d if isinstance(d, bytes) else json.dumps(d).encode()) + b"\n")
    def type(self, b): self.line({"in": base64.b64encode(b).decode()})
    def more(self):
        l = self.f.readline()
        if not l: return False
        d = json.loads(l); assert len(d) == 1, d
        if "end" in d: self.end = d["end"]
        else: self.seen += base64.b64decode(d["out"])
        return True
    def until(self, b):
        assert 'result' in self.first, self.first
        while b not in self.seen: assert self.more() and self.end is None, (self.seen[-200:], self.end)
        return self
    def over(self):
        while self.more(): pass
        return self.end
P
  printf '%s\n' "$1" >> "$T/app.py"
  run python3 -B "$T/app.py" "$(SOCK)"
  echo "$output"
  [ "$status" -eq 0 ]
}
nothing_left() { ! pgrep -f 'sh/terminal.py|instance attach'; }

# --- a login at the console ---

@test "console user: written with its hash, the file its owner's alone; shown without it" {
  tenant acme 1 '{}' "$FOUR"
  chmod 644 "$F"
  go instance create acme web1 "${sized[@]}" --tenant-keys --json; [ "$status" -eq 0 ]
  [ "$(stat -c %a "$F")" = 644 ]
  go instance create acme web2 "${sized[@]}" --console-user rob --console-password-hash - --json <<< "$HASH"
  [ "$status" -eq 0 ]
  [ "$(stat -c %a "$F")" = 600 ]
  [ "$(H="$HASH" yq '.instances.web2.console | .user + " " + (.password_hash == strenv(H) | tostring)' "$F")" = "rob true" ]
  [ "$(yq '.instances.web1 | has("console")' "$F")" = false ]
  no_hash
  go validate acme; [ "$status" -eq 0 ]; no_hash
  go instance list acme --json; no_hash
  [ "$(yq -p=json -oy '[.[] | .console_user] | @json' <<< "$output")" = '[null,"rob"]' ]
  go plan acme; [ "$status" -eq 0 ]; no_hash
  go apply acme -y; [ "$status" -eq 0 ]; no_hash
  [ -z "$(find "$HOME" -type f -perm /077 -exec grep -lF -- "${HASH:20}" {} +)" ]
  go instance show acme web2 --json; no_hash
  [ "$(yq -p=json .console_user <<< "$output")" = rob ]
  go instance show acme web2; [[ "$output" == *"Console login: rob"* ]]
  go show acme --json; no_hash
  # the next change to the file keeps it so, and one taken out is named still
  "$CTM" -q instance remove acme web2
  [ "$(stat -c %a "$F")" = 600 ]
  go instance list acme --json
  [ "$(yq -p=json -oy '.[] | select(.name == "web2") | .state + " " + .console_user' <<< "$output")" = "removed rob" ]
  # a provider's words have it masked
  FAKE_TOFU_QUOTE="$HASH" FAKE_TOFU_FAIL=plan go plan acme
  [ "$status" -eq 1 ]; no_hash
  grep -rq 'CONSOLE_PASSWORD_HASH>' "$XDG_STATE_HOME" "$XDG_CACHE_HOME"
}

@test "console user: - reads the hash from stdin, so that no command line has it" {
  tenant acme 1 '{}' "$FOUR"
  go instance create acme web2 "${sized[@]}" --console-user rob --console-password-hash - <<< "$HASH"
  [ "$status" -eq 0 ]; no_hash
  [ "$(yq '.instances.web2.console.password_hash' "$F")" = "$HASH" ]
  go instance create acme web3 "${sized[@]}" --console-user rob --console-password-hash - --json < /dev/null; refused 64 "console_password_hash required"
}

@test "console user: both or neither, no root, a sha512 hash alone; never quoted" {
  tenant acme 1 '{}' "$FOUR"
  cp "$F" "$T/was"
  new() { go instance create acme web1 "${sized[@]}" "$@" --json; [[ "$output$stderr" != *SECRETWORD* ]]; cmp "$F" "$T/was"; }
  new --console-user rob; refused 64 "console_password_hash required"
  new --console-password-hash "$HASH"; refused 64 "console_user required"
  new --console-user= --console-password-hash=; refused 64 "console_user required"
  local bad
  for bad in root Rob 'ro b' 1rob a.b "$(printf 'a%.0s' {1..33})"; do
    new --console-user "$bad" --console-password-hash "$HASH"; refused 64 "console_user invalid"
  done
  for bad in SECRETWORD '$6$SECRETWORD' '$y$j9T$SECRETWORD$abc' '$5$abc$SECRETWORD' "${HASH}x" "${HASH/\$6/\$1}"; do
    # by stdin: an anfs of before 0.53 logs what is an argument
    new --console-user rob --console-password-hash - <<< "$bad"; refused 64 "console_password_hash invalid"
  done
  run ! grep -r SECRETWORD "$XDG_STATE_HOME"
  # the same in a file written by hand
  local c
  for c in 'SECRETWORD' '{user: rob}' '{user: root, password_hash: "'"$HASH"'"}' '{user: rob, password_hash: SECRETWORD}' '{user: rob, password: SECRETWORD, password_hash: "'"$HASH"'"}'; do
    printf 'instances:\n  web1: {image: debian-13, cores: 1, memory: 512M, disk: 10G, console: %s}\n' "$c" > "$F"
    go validate acme; [ "$status" -eq 1 ]
    [[ "$output" == *"instances.web1.console"* && "$output$stderr" != *SECRETWORD* ]]
    go instance list acme --json; [ "$status" -eq 0 ]; [[ "$output$stderr" != *SECRETWORD* ]]
  done
}

@test "console user: by the door; the hash is sensitive, and in no answer, log or command quoted" {
  tenant acme 1 '{}' "$FOUR"
  door
  call rpc.discover
  [ "$(jl '.result.methods[] | select(.name == "ctm.instance.create") | .params[] | select(.name == "console_password_hash") | .["x-anfs-sensitive"]')" = true ]
  local p='"tenant":"acme","image":"debian-13","cores":1,"memory":"512M","disk":"10G","console_user":"rob"'
  call ctm.instance.create "{$p,\"name\":\"web1\",\"console_password_hash\":\"SECRETWORD\"}"
  [ "$(fault)" = "console_password_hash invalid" ]; [[ "$output" != *SECRETWORD* ]]
  call ctm.instance.create "{$p,\"name\":\"web1\"}"
  [ "$(fault)" = "console_password_hash required" ]
  call ctm.instance.create "{$p,\"name\":\"web1\",\"console_password_hash\":\"$HASH\"}"
  [ "$(jl '.result[] | select(has("result")) | .result.status')" = pending ]; no_hash
  # a failure has its command line
  local s
  for s in false true; do
    call ctm.instance.create "{$p,\"name\":\"web1\",\"console_password_hash\":\"$HASH\",\"streaming\":$s}"
    no_hash; [[ "$output" == *"--console-password-hash="[-\<]* ]]
    # streaming, an anfs of before 0.53 says it in the line before the last
    [[ "$output" =~ \"field\\?\":\ ?\\?\"name\\?\",\ ?\\?\"code\\?\":\ ?\\?\"taken ]]
  done
  run ! grep -r SECRETWORD "$XDG_STATE_HOME"
  call ctm.instance.list '{"tenant":"acme"}'
  [ "$(jl '.result[0].console_user')" = rob ]
}

# --- the terminal ---

@test "terminal: on a person's, raw, its size told, Ctrl-] leaves; the log says which, not what" {
  tenant acme 1
  "$CTM" -q apply acme -y
  go instance attach acme web1; [ "$status" -eq 77 ]
  cat > "$T/person.py" <<'P'
import fcntl, os, pty, struct, sys, termios
pid, fd = pty.fork()
if pid == 0: os.execv(sys.argv[1], [sys.argv[1], "instance", "attach", "acme", "web1"])
fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("4H", 33, 101, 0, 0))
seen = b""
def until(b):
    global seen
    while b not in seen: seen += os.read(fd, 4096)
until(b"login: "); os.write(fd, b"hush\x03"); until(b"HUSH\x03")
os.write(fd, b"size\r"); until(b"101x33")
fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("4H", 40, 90, 0, 0)); import time; time.sleep(1)
os.write(fd, b"size\r"); until(b"90x40")
os.write(fd, b"\x1d"); until(b"closed: left")
sane = termios.tcgetattr(fd)[3] & termios.ICANON
print("left", os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1]), bool(sane))
P
  run timeout 60 python3 "$T/person.py" "$CTM"
  echo "$output"
  [ "$output" = "left 0 True" ]
  cat "$XDG_STATE_HOME/anfs/anfs.log"
  grep -q "the console of lab/acme's web1 at lab (VM $VM): asked for by .*, at a terminal" "$XDG_STATE_HOME/anfs/anfs.log"
  grep -q "(VM $VM): open .* s, for .*; closed: left" "$XDG_STATE_HOME/anfs/anfs.log"
  run ! grep -ri 'hush\|PVEVNC' "$HOME"
  no_secret
  nothing_left
}

@test "terminal: by the door, both ways, whole; it ends when the guest's side does" {
  tenant acme 1
  door
  "$CTM" -q apply acme -y
  app 't = T(site="lab", cols=100, rows=30)
print(t.first)
t.until(b"login: "); t.type(b"size\r"); t.until(b"100x30")
t.line({"size": [70, 20]}); t.type("size\r".encode()); t.until(b"70x20")
t.type(bytes(range(256)) * 60); t.until(bytes(range(256)).upper()[-100:] )
while len(t.seen) < 15360: t.more()
t.seen = b""; t.type(b"flood\r"); t.until(b"x" * 300000 + b"\r\n")
t.type(b"logout\r"); print(t.over()); print(t.seen[-5:])'
  [ "${lines[0]}" = "{'jsonrpc': '2.0', 'id': 1, 'result': {'open': True}}" ]
  [ "${lines[1]}" = "Proxmox closed the terminal" ]
  [ "${lines[2]}" = "b'bye\\r\\n'" ]
  grep -q "for process [0-9]* of user $(id -u), by the door; closed: Proxmox closed the terminal" "$XDG_STATE_HOME/anfs/anfs.log"
  run ! grep -r PVEVNC "$HOME" "$T/door.log" "$T/calls"
  no_secret
  until_ok nothing_left
}

@test "terminal: it ends with its caller, unused, or on a line that is none; nothing runs on" {
  tenant acme 1
  export _CTM_TERMINAL_IDLE=4
  door
  "$CTM" -q apply acme -y
  app 't = T(); t.until(b"login: "); t.s.shutdown(socket.SHUT_RDWR)
print("gone")'
  until_ok nothing_left
  until_ok grep -q "WS $VM closed: gone" "$T/calls"
  # a size is nothing typed; what is typed is
  app 't = T(); t.until(b"login: "); a = time.time()
time.sleep(2.5); t.type(b"x"); time.sleep(2.5); t.line({"size": [70, 20]}); why = t.over()
print(why, 6 <= time.time() - a < 9)'
  [[ "$output" == "nothing was typed for "*" True" ]]
  local bad
  for bad in 'b"{}"' 'b"x"' '{"in": "?"}' '{"in": 3}' '{"in": "", "size": [1, 1]}' '{"size": [0, 1]}' '{"size": [80]}' '{"size": [True, 1]}' 'b"[1]"' 'b"7" * 70000'; do
    app "t = T(); t.until(b'login: '); t.line($bad); print(t.over())"
    [ "$output" = "a line that is not a terminal's" ]
  done
  until_ok nothing_left
  # the door itself gone
  app 't = T(); t.until(b"login: "); os.kill('"$DOOR_PID"', 9); print(t.over())'
  until_ok nothing_left
}

@test "terminal: 8 at once beside the calls, no lock held, a connection of its own" {
  local vms="" i
  for i in {1..8}; do vms+="web$i: {image: debian-13, cores: 1, memory: 512M, disk: 10G}, "; done
  tenant acme 1 "{${vms%, }}" "{instances: 8, cores: 16, memory: 4G, disk: 80G}"
  door
  "$CTM" -q apply acme -y
  app 'ts = [T("web%d" % i) for i in range(1, 9)]
for t in ts: t.until(b"login: ")
n = T(); print(n.first["error"]["code"])
n.line({"jsonrpc": "2.0", "id": 2, "method": "ctm.tenant.list"}); print(json.loads(n.f.readline())["result"][0]["tenant"])
import subprocess; print(subprocess.run([os.environ["HOME"] + "/.local/bin/ctm", "-q", "apply", "acme", "-y"]).returncode)
ts[0].s.shutdown(socket.SHUT_WR); print(ts[0].over()); time.sleep(3)
n = T(); print(n.first["result"])
n = T.__new__(T); n.s = socket.socket(socket.AF_UNIX); n.s.connect(sys.argv[1]); n.f = n.s.makefile("rb")
# a call that goes on: it waits for an apply, which waits for go
f, go = os.environ["ANFS_CTM_TENANTS_DIR"] + "/lab/acme/lab.yml", os.environ["HOME"] + "/go"
s = open(f).read().replace("cores: 1", "cores: 2"); open(f, "w").write(s)
a = subprocess.Popen([os.environ["HOME"] + "/.local/bin/ctm", "-q", "apply", "acme", "-y"], stdout=subprocess.DEVNULL, env={**os.environ, "FAKE_TOFU_WAIT": go})
while not os.path.exists(go + ".on"): time.sleep(0.1)
n.line({"jsonrpc": "2.0", "id": 10, "method": "ctm.tenant.plan", "params": {"tenant": "acme"}})
n.line({"jsonrpc": "2.0", "id": 2, "method": "ctm.instance.attach", "params": {"tenant": "acme", "name": "web1"}})
print(next(d for d in map(json.loads, n.f) if d["id"] == 2)["error"]["code"])
open(go, "w").close(); a.wait()'
  [ "$output" = "-32003"$'\n'"lab/acme"$'\n'0$'\n'"its caller closed it"$'\n'"{'open': True}"$'\n'-32600 ]
  until_ok nothing_left
}

@test "terminal: an instance has one; another ends it, and one that does not listen too" {
  tenant acme 1
  door
  "$CTM" -q apply acme -y
  app 'a = T(); a.until(b"login: ")
b = T(); b.until(b"login: "); print(a.over()); b.type(b"size\r"); b.until(b"80x24")
print(b.end)
# it says more than its caller takes, and hears nothing
b.type(b"flood\r" * 40); time.sleep(3); t = time.time()
c = T(); c.until(b"login: "); print(2 < time.time() - t < 15)
c.s.shutdown(socket.SHUT_WR); print(c.over())'
  [ "$output" = "it was opened somewhere else"$'\n'None$'\n'True$'\n'"its caller closed it" ]
  [ "$(stat -c %a "$XDG_STATE_HOME/anfs/tools/ctm/sites/lab/lab/acme/console-$VM")" = 600 ]
  until_ok nothing_left
}

@test "terminal: only the tenant's own that runs; what cannot be has its code" {
  tenant acme 1; tenant beta 2
  door
  fails() { call ctm.instance.attach "$1"; [ "$(fault)" = "$2" ]; }
  fails '{"tenant":"acme","name":"web1"}' "name pending"
  "$CTM" -q apply acme -y; "$CTM" -q apply beta -y
  fails '{"tenant":"acme","name":"nope"}' "name unknown"
  fails '{"tenant":"nope","name":"web1"}' "tenant unknown"
  fails '{"tenant":"acme"}' "name required"
  fails '{"tenant":"acme","name":"web1","cols":"80"}' "cols invalid"
  fails '{"tenant":"acme","name":"web1","rows":0}' "rows invalid"
  fails '{"tenant":"acme","name":"web1","cols":true}' "cols invalid"
  call ctm.instance.attach '{"tenant":"acme","name":"web1","json":true}'; [ "$(jl .error.code)" = -32602 ]
  call ctm.instance.attach '{"tenant":"--trace","name":"web1"}'; [ "$(fault)" = "tenant invalid" ] || [ "$(fault)" = "tenant unknown" ]
  # another tenant's VM ID in ctm's record: nothing is asked of Proxmox
  cp "$STATE/sites/lab/lab/acme/model.json" "$T/model"
  yq -i -p=json -o=json '.instances.web1.vm_id = 4300201' "$STATE/sites/lab/lab/acme/model.json"
  : > "$T/calls"
  call ctm.instance.attach '{"tenant":"acme","name":"web1"}'
  [[ "$(jl .error.message)" == *"refused"*"not the tenant's"* ]]
  [ ! -s "$T/calls" ]
  cp "$T/model" "$STATE/sites/lab/lab/acme/model.json"
  # in no pool of the tenant's
  pve_set ".vms[\"$VM\"].pool = \"ctm/beta\""
  fails '{"tenant":"acme","name":"web1"}' "name pending"
  pve_set ".vms[\"$VM\"].pool = \"ctm/acme\""
  "$CTM" -q instance down acme web1
  fails '{"tenant":"acme","name":"web1"}' "name stopped"
  "$CTM" -q instance remove acme web1
  fails '{"tenant":"acme","name":"web1"}' "name removed"
  run ! grep termproxy "$T/calls"
}

@test "terminal: a token without VM.Console says which cim gives it; a refusal is told, no ticket in it" {
  tenant acme 1
  door
  "$CTM" -q apply acme -y
  pve_set '.console = "none"'
  call ctm.instance.attach '{"tenant":"acme","name":"web1"}'
  [ "$(jl .error.code)" = 1 ]
  [[ "$(jl .error.message)" == *"has no VM.Console, which cim 0.17.5's cim cluster apply gives it"* ]]
  [[ "$(jl .error.data.next)" == "cim cluster apply"* ]]
  # the cim it names is there: this checkout's, or one before it
  [ "$(printf '%s\n' "$(sed -n 's/^CTM_CONSOLE_CIM=//p' "$CTM")" "$(yq '.version' "$PKG/../cloud-infrastructure-manager/package.yml")" | sort -V | head -n 1)" = "$(sed -n 's/^CTM_CONSOLE_CIM=//p' "$CTM")" ]
  local how
  for how in deny mute; do
    pve_set ".console = \"$how\""
    call ctm.instance.attach '{"tenant":"acme","name":"web1"}'
    [[ "$(jl .error.message)" == *"web1's console did not open"* ]]
    [[ "$output" != *PVEVNC* ]]
  done
  kill "$PVE_PID"; wait "$PVE_PID" 2>/dev/null || true
  call ctm.instance.attach '{"tenant":"acme","name":"web1"}'
  [[ "$(jl .error.message)" == *"the cluster could not be asked"* ]]
  run ! grep -r PVEVNC "$HOME" "$T/door.log"
  no_secret
  until_ok nothing_left
}
