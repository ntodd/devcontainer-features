#!/usr/bin/env bash
# Unit tests for src/orca/orca-serve.sh: what it clears and how it starts the
# runtime, against a fake runtime and a stubbed orca-install.sh. The profile
# outlives the container (in the feature's volume, or a HOME that is one), so
# state the last container's runtime left there is still around when a rebuilt
# one starts. Linux only, like the script, and needs python3:
#
#   bash test/orca/unit/test-orca-serve.sh
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
SRC="$HERE/../../../src/orca"
W=$(mktemp -d)
trap 'kill $(jobs -p) 2>/dev/null; pkill -9 -f -- "$W/" 2>/dev/null; rm -rf "$W"' EXIT

# The script finds orca-install.sh next to itself; a stub stands in for it.
mkdir -p "$W/bin"
cp "$SRC/orca-serve.sh" "$W/bin/orca-serve.sh"
printf '#!/bin/sh\necho "${ORCA_VERSION:-latest}" >"%s"\n' "$W/version" >"$W/bin/orca-install.sh"

export HOME="$W/home"
export ORCA_RUNTIME_ROOT="$W/root"
export ORCA_SERVE_PORT=47124
export ORCA_PAIRING_ADDRESS=env-1
# State in HOME, as without the feature's volume (test-orca-state.sh covers it).
export ORCA_STATE_VOLUME=
CFG="$HOME/.config/orca"
ARGS="$W/apprun.args"

# A runtime that records how it was started, then listens on its port. Like
# the real one, it refuses flags it doesn't know. FAKE_BOOT: "exit" dies before
# listening, "hang" never listens.
mkdir -p "$ORCA_RUNTIME_ROOT/1.0.0/bin" "$ORCA_RUNTIME_ROOT/1.0.0/orcad"
cat >"$ORCA_RUNTIME_ROOT/1.0.0/bin/orca-ide" <<EOF
#!/bin/bash
echo "\$*" >"$ARGS"
echo "\${NODE_OPTIONS:-none} \${ORCA_NODE_OPTIONS:-none}" >"$ARGS.node"
[ "\$1" = serve ] && shift
port=
while [ \$# -gt 0 ]; do
  case "\$1" in
    --port) port=\$2; shift ;;
    --pairing-address) shift ;;
    --supervise | --force | --no-pairing) ;;
    *) echo "Unknown flag \$1 for command: serve"; exit 1 ;;
  esac
  shift
done
case "\${FAKE_BOOT:-}" in
  exit)
    echo "boot failed: no such profile"
    exit 1 ;;
  hang) exec -a "\$0" sleep 60 ;;
esac
exec -a "$ORCA_RUNTIME_ROOT/1.0.0/node" python3 "$ORCA_RUNTIME_ROOT/1.0.0/orcad/orcad.js" "\$port"
EOF
cat >"$ORCA_RUNTIME_ROOT/1.0.0/orcad/orcad.js" <<'PY'
import socket, sys, time
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", int(sys.argv[1])))
s.listen()
time.sleep(120)
PY
chmod +x "$ORCA_RUNTIME_ROOT/1.0.0/bin/orca-ide"
ln -sfn "$ORCA_RUNTIME_ROOT/1.0.0" "$ORCA_RUNTIME_ROOT/current"

pass=0 fail=0
check() {
  if eval "$2"; then pass=$((pass + 1)); echo "ok   $1"
  else fail=$((fail + 1)); echo "FAIL $1"; sed 's/^/     | /' "$W/out" 2>/dev/null; fi
}

# What a runtime from a previous container leaves in HOME.
leftovers() {
  mkdir -p "$CFG"
  echo '{"pid":3835,"bootId":"same-kernel-as-this-container"}' >"$CFG/orcad.lock"
  rm -f "$CFG/o-3835-f235.sock"
  python3 -c "import socket; socket.socket(socket.AF_UNIX).bind('$CFG/o-3835-f235.sock')"
  : >"$CFG/SingletonLock"
}
paired() { echo '{"devices":[{"lastSeenAt": 1792611797280}]}' >"$CFG/orca-devices.json"; }
unpaired() { rm -f "$CFG/orca-devices.json"; }
stop_fake() { pkill -9 -f -- "$ORCA_RUNTIME_ROOT/" 2>/dev/null; sleep 0.3; }
serving() { (exec 3<>"/dev/tcp/127.0.0.1/$ORCA_SERVE_PORT") 2>/dev/null; }
rc() { cat "$W/rc"; }
run() {
  rm -f "$ARGS"
  bash "$W/bin/orca-serve.sh" >"$W/out" 2>&1
  echo $? >"$W/rc"
  for _ in $(seq 1 20); do [ -s "$ARGS" ] && break; sleep 0.1; done
}
started_with() { [ -s "$ARGS" ] && grep -q -- "$1" "$ARGS"; }
listen() {
  python3 -c "import socket,time
s=socket.socket(); s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1)
s.bind(('127.0.0.1',$ORCA_SERVE_PORT)); s.listen(); time.sleep(120)" &
  LPID=$!
  sleep 0.5
}
unlisten() { kill "$LPID"; wait "$LPID" 2>/dev/null; }

# 1. A rebuilt container: nothing serving, the old runtime's lock, socket and
#    Singleton file still in HOME. They're stale, so they go.
leftovers && paired
run
check "clears the old runtime's lock" '[ ! -e "$CFG/orcad.lock" ]'
check "clears the old runtime's sockets" '[ ! -e "$CFG/o-3835-f235.sock" ]'
check "clears Singleton files" '[ ! -e "$CFG/SingletonLock" ]'

# 2. The supervisor's give-up record (6 failures in 15 minutes) is about the
#    old container's runtime too, so the supervised start overrides it.
check "starts supervised" 'started_with --supervise'
check "starts with --force, past an old give-up record" 'started_with --force'

check "only returns once the runtime is serving" '[ "$(rc)" = 0 ] && serving'
stop_fake

# 3. So does a profile no device has paired with: offers are made by the
#    running server (test-orca-pair.sh).
leftovers && unpaired
run
check "a new profile starts supervised too" 'started_with --supervise && started_with --no-pairing && serving'
stop_fake

# 4. Something is serving: it's running, so nothing of its is stale.
leftovers && paired
listen
run
check "leaves a serving runtime's lock alone" '[ -e "$CFG/orcad.lock" ] && [ -e "$CFG/o-3835-f235.sock" ]'
check "doesn't start a second runtime" '[ ! -s "$ARGS" ]'
unlisten

# 5. A runtime that dies while booting is a failed start, and says why.
leftovers && unpaired
FAKE_BOOT=exit run
check "a runtime that exits during boot is a failure" '[ "$(rc)" != 0 ]'
check "and the reason is printed" 'grep -q "boot failed: no such profile" "$W/out"'

# 6. One that never listens is a failure too, but it's left running: it may
#    only be slow.
FAKE_BOOT=hang ORCA_SERVE_WAIT=2 run
check "a runtime that doesn't listen in time is a failure" '[ "$(rc)" != 0 ] && grep -q "after 2s" "$W/out"'
check "and is left to finish booting" 'pgrep -f -- "$ORCA_RUNTIME_ROOT/" >/dev/null'

stop_fake

# 7. A repo's NODE_OPTIONS are for its own Node, not Orca's.
NODE_OPTIONS="--require x" run
check "keeps the repo's NODE_OPTIONS out of Orca's Node" 'grep -qx -- "none --require x" "$ARGS.node"'
stop_fake

# 8. --restart replaces the server and leaves the terminal host, which has the
#    terminals and the agents in them. These stand in for Orca's processes, by
#    their command lines: the supervisor and orcad, the latter also as a server
#    a client updated; the daemon and terminal host, one from an older version;
#    and an agent waiting on the CLI. The supervisor stops orcad itself, so a
#    TERM goes to it alone.
R="$ORCA_RUNTIME_ROOT"
mkdir -p "$R/1.0.0/orcad/out/cli" "$R/0.9.0/orcad/bin" "$CFG/.orca-remote/orcad-1.0.1"
cat >"$R/1.0.0/orcad/out/cli/index.js" <<'PY'
import os, signal, sys, time
def stop(*_):
    time.sleep(0.5)
    os.kill(int(os.environ["ORCAD"]), signal.SIGKILL)
    open(os.environ["CLEAN"], "w").write("clean")
    os._exit(0)
if sys.argv[1] == "serve":
    signal.signal(signal.SIGTERM, stop)
time.sleep(120)
PY
cat >"$R/1.0.0/orcad/orcad-server.js" <<'PY'
import os, signal, time
signal.signal(signal.SIGTERM, lambda *_: open(os.environ["CLEAN"] + ".orcad-term", "w").write("TERM"))
time.sleep(120); time.sleep(120)
PY
cp "$R/1.0.0/orcad/orcad-server.js" "$CFG/.orca-remote/orcad-1.0.1/orcad.js"
echo 'import time; time.sleep(120)' | tee "$R/1.0.0/orcad/daemon-entry.js" >"$W/sleep.py"
export CLEAN="$W/clean"
# proc <argv[0]> <script> [arguments]
proc() { bash -c 'exec -a "$0" python3 "$@"' "$1" "${@:2}" & }
processes() {
  local orcad_js=${1:-$R/1.0.0/orcad/orcad-server.js} index="$R/1.0.0/orcad/out/cli/index.js"
  local sup_js=${2:-$index}
  rm -f "$W/clean" "$W/clean.orcad-term"
  proc "$R/1.0.0/node" -u -X utf8 "$orcad_js" --port 1; orcad=$!
  sleep 0.3
  ORCAD=$orcad proc "$R/1.0.0/node" "$sup_js" serve --supervise; sup=$!
  proc "$R/1.0.0/node" -u "$R/1.0.0/orcad/daemon-entry.js"; daemon=$!
  proc "$R/0.9.0/orcad/bin/orca-terminal-host" "$W/sleep.py"; host=$!
  proc "$R/1.0.0/node" "$index" terminal wait; cli=$!
  sleep 0.5
}
alive() { kill -0 "$1" 2>/dev/null; }
restart() {
  rm -f "$ARGS" "$W/version"
  SECONDS=0
  bash "$W/bin/orca-serve.sh" --restart "$@" >"$W/out" 2>&1
  echo $? >"$W/rc"
}
end() { kill -9 "$sup" "$orcad" "$daemon" "$host" "$cli" 2>/dev/null; wait "$sup" "$orcad" "$daemon" "$host" "$cli" 2>/dev/null; stop_fake; }
paired
processes
restart
check "restart: the server is replaced" '[ "$(rc)" = 0 ] && ! alive $sup && ! alive $orcad && serving'
check "restart: the supervisor gets to stop orcad itself" '[ -e "$W/clean" ] && [ ! -e "$W/clean.orcad-term" ]'
check "restart: the terminal host and its daemon keep running" 'alive $host && alive $daemon'
check "restart: so does an agent waiting on the CLI" 'alive $cli'
check "restart: doesn't take the terminal host for a booting server" '[ "$SECONDS" -lt 15 ]'
end
processes "$CFG/.orca-remote/orcad-1.0.1/orcad.js"
restart
check "restart: a server a client updated is replaced too" '! alive $sup && ! alive $orcad && alive $host'
end
mkdir -p "$CFG/.orca-remote/orcad-1.0.1/out/cli"
cp "$R/1.0.0/orcad/out/cli/index.js" "$CFG/.orca-remote/orcad-1.0.1/out/cli/index.js"
processes "$CFG/.orca-remote/orcad-1.0.1/orcad.js" "$CFG/.orca-remote/orcad-1.0.1/out/cli/index.js"
restart
check "restart: and by its own supervisor" '! alive $sup && ! alive $orcad && alive $host && [ -e "$W/clean" ] && [ ! -e "$W/clean.orcad-term" ]'
end
processes
kill -9 "$sup"; wait "$sup" 2>/dev/null
restart
check "restart: orcad with no supervisor is stopped" '[ "$(rc)" = 0 ] && ! alive $orcad && alive $host'
end
processes
restart --all
check "restart --all: stops the terminals as well" '[ "$(rc)" = 0 ] && ! alive $sup && ! alive $orcad && ! alive $host && ! alive $daemon && serving'
end

# 9. What has the port isn't a server this recognizes: a later Orca names it
#    differently, or it's something else and Orca's server died. Stopping the
#    terminals is for whoever asked to decide.
processes
kill -9 "$sup" "$orcad"; wait "$sup" "$orcad" 2>/dev/null
listen
restart
check "restart: an unrecognized server fails it, and names --all" '[ "$(rc)" != 0 ] && grep -q -- "--restart --all" "$W/out" && [ ! -s "$ARGS" ]'
check "restart: and nothing is stopped" 'alive $LPID && alive $host && alive $daemon'
unlisten
end

#    The same with orcad's supervisor still there, waiting to start it again.
processes
kill -9 "$orcad"; wait "$orcad" 2>/dev/null
listen
restart
check "restart: a supervisor alone doesn't make the port Orca's" '[ "$(rc)" != 0 ] && alive $sup && alive $LPID && alive $host'
unlisten
end

# 10. Only the terminals are running: a restart was cut short, or the server
#     died for good. Any start brings a server back to them.
processes
kill -9 "$sup" "$orcad"; wait "$sup" "$orcad" 2>/dev/null
SECONDS=0
run
check "terminals with no server: a start keeps them" '[ "$(rc)" = 0 ] && serving && alive $host && alive $daemon'
check "terminals with no server: and doesn't wait for one to boot" '[ "$SECONDS" -lt 15 ]'
end

# 11. The new port is taken: the server that's running stays.
processes
mkdir -p "$HOME/.local/state/orca-feature" && echo 47001 >"$HOME/.local/state/orca-feature/port"
listen
restart
check "restart: fails if something else has the port" '[ "$(rc)" != 0 ] && grep -q "something else" "$W/out"'
check "restart: and stops nothing" 'alive $sup && alive $orcad && alive $host'
unlisten
end

# 12. A shell whose command line has a server's path in it isn't the server.
processes
bash -c ": $R/1.0.0/orcad/orcad-server.js; bash $W/bin/orca-serve.sh --restart; echo survived; :" >"$W/out" 2>&1
check "restart: leaves a shell that names the server alone" 'grep -q survived "$W/out" && ! alive $orcad'
end

processes
bash -c ": $R/1.0.0/orcad/orcad-server.js; bash $W/bin/orca-serve.sh --restart --all; echo survived; :" >"$W/out" 2>&1
check "restart --all: does too, and so does whatever else names a runtime" 'grep -q survived "$W/out" && ! alive $orcad && ! alive $host'
end

# 13. Run in one of the terminals that --all stops: it finishes anyway.
cat >"$W/host.py" <<'PY'
import os, pty, sys
pid, fd = pty.fork()
if pid == 0:
    os.execvp("bash", ["bash", "-c", sys.argv[1]])
while True:
    os.read(fd, 1024)
PY
rm -f "$ARGS"
proc "$R/1.0.0/orcad/bin/orca-terminal-host" "$W/host.py" "bash $W/bin/orca-serve.sh --restart --all"; host=$!
for _ in $(seq 1 60); do [ -s "$ARGS" ] && serving && break; sleep 0.5; done
check "restart --all: works from a terminal it stops" '! alive $host && [ -s "$ARGS" ] && serving'
wait "$host" 2>/dev/null
stop_fake

# 14. A path with a space in it.
SPACED="$W/a b"
mkdir -p "$SPACED" && cp -a "$R/1.0.0" "$SPACED/1.0.0" && ln -sfn "$SPACED/1.0.0" "$SPACED/current"
proc "$SPACED/1.0.0/node" "$SPACED/1.0.0/orcad/orcad-server.js"; orcad=$!
proc "$SPACED/1.0.0/orcad/bin/orca-terminal-host" "$W/sleep.py"; host=$!
sleep 0.5
ORCA_RUNTIME_ROOT=$SPACED restart
check "restart: finds a server whose path has a space in it" '[ "$(rc)" = 0 ] && ! alive $orcad && alive $host'
kill -9 "$host"; wait "$orcad" "$host" 2>/dev/null; stop_fake

# 15. The version it was last started with, for a restart from a shell that
#     doesn't have it (over ssh), or has Orca's own (one of its terminals). The
#     container's start goes by the container.
version() { cat "$W/version"; }
ORCA_VERSION=1.2.3 run
check "version: a start uses ORCA_VERSION" '[ "$(version)" = 1.2.3 ]'
restart
check "version: a restart without one keeps it" '[ "$(version)" = 1.2.3 ]'
ORCA_VERSION=0.1.0+913a6411c676 restart
check "version: so does one from a terminal of Orca's" '[ "$(version)" = 1.2.3 ]'
stop_fake; rm -f "$W/version"
bash "$W/bin/orca-serve.sh" --pair desktop >"$W/out" 2>&1
check "version: and a start for a pairing offer" '[ "$(version)" = 1.2.3 ]'
ORCA_VERSION=1.2.4 restart
check "version: a restart with one uses that" '[ "$(version)" = 1.2.4 ]'
stop_fake; rm -f "$W/version"
run
check "version: a start without one is back on the option" '[ "$(version)" = latest ]'
restart
check "version: and so are restarts after it" '[ "$(version)" = latest ]'
stop_fake

# 16. So is the port, with nothing left running to go by. One that can't be a
#     port is refused before anything stops.
ORCA_SERVE_PORT=47125 run
stop_fake
env -u ORCA_SERVE_PORT bash "$W/bin/orca-serve.sh" --restart >"$W/out" 2>&1
check "port: a restart keeps it, even with Orca gone" 'started_with "--port 47125 "'
for port in 67680 0 abc; do
  ORCA_SERVE_PORT=$port restart
  check "port: refuses $port and stops nothing" '[ "$(rc)" = 2 ] && [ ! -s "$ARGS" ] && [ "$(cat "$HOME/.local/state/orca-feature/port")" = 47125 ] && (exec 3<>/dev/tcp/127.0.0.1/47125) 2>/dev/null'
done
stop_fake

echo
echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
