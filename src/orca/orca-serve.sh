#!/usr/bin/env bash
# Start this container's own Orca runtime. The feature runs it as its
# postStartCommand; run `orca-serve --restart` by hand to restart it, and
# `orca-serve --pair desktop|mobile` for a pairing offer (see below).
#
# Why in the container rather than on the host: Orca resolves SSH targets from
# the *client*, not from the runtime, so "host runtime + SSH into the container"
# is not a combination that exists. Running the runtime inside the container is
# what puts agents on its toolchain and DB. Clients reach it over the network,
# for example a Foreman environment's tailnet name: Foreman publishes no ports,
# and its userspace tailscaled hands inbound tailnet connections to
# 127.0.0.1:<port>, which the runtime's 0.0.0.0 bind covers.
#
# orca-install.sh keeps the runtime up to date, so a new Orca release takes a
# restart rather than an image rebuild. It and the rest of Orca's state live in
# the feature's volume (see place_state), so a rebuild keeps them.
#
# --supervise: restarts the server with growing delays if it dies. After 6
#   failures in 15 minutes it exits 0 and refuses supervised runs until a new
#   build is installed or --force is passed; a dead runtime whose log ends that
#   way is in that state.
#
# It's Orca's server build, which is orcad on a Node of its own: no Electron,
# X server or session bus.
set -uo pipefail

# A restart runs in a session of its own, so it finishes even when what asked
# for it is a terminal that it stops.
if [ "${1:-}" = --restart ] && [ -z "${ORCA_SERVE_DETACHED:-}" ]; then
  ORCA_SERVE_DETACHED=1 setsid -w bash "$0" "$@" </dev/null
  exit
fi
unset ORCA_SERVE_DETACHED

# The feature's options (written by install.sh next to this script) are the
# defaults; environment variables override them. Exported so orca-install.sh,
# run below, checks the same port and installs the same version.
here=$(dirname "$(readlink -f "$0")")
# shellcheck source=/dev/null
[ -r "$here/options" ] && . "$here/options"
OWN_PORT=${ORCA_SERVE_PORT:-}
export ORCA_SERVE_PORT="${ORCA_SERVE_PORT:-${ORCA_DEFAULT_PORT:-6768}}"
PORT=$ORCA_SERVE_PORT

# Orca runs on a Node of its own, which can't load what a repo's NODE_OPTIONS
# may ask for. Handed over under the name Orca's own launchers use.
if [ -n "${NODE_OPTIONS:-}" ]; then
  export ORCA_NODE_OPTIONS=$NODE_OPTIONS
  unset NODE_OPTIONS
fi

# What the runtime was last started with, for a shell that doesn't have it. An
# SSH session gets neither TS_HOSTNAME nor an ORCA_* set on the container.
STATE="$HOME/.local/state/orca-feature"
saved() { cat "$STATE/$1" 2>/dev/null; }

# The version to run. In its terminals Orca sets ORCA_VERSION to its own build
# (0.1.0+<hash>), so there, and for a restart or a pairing from a shell without
# one, it's what the runtime was last started with.
case ${ORCA_VERSION:-}${1:+ $1} in
  *+* | " "*) ORCA_VERSION=$(saved version) ;;
esac
VERSION=${ORCA_VERSION:-}
export ORCA_VERSION="${VERSION:-${ORCA_DEFAULT_VERSION:-}}"

# Orca's state: its profile (~/.config/orca: the E2EE keypair, paired devices,
# repos, sessions), its credential directory (~/.orca), the runtime install,
# and the worktrees it makes (~/orca/workspaces, its default worktree
# directory). The feature mounts a volume per environment at
# /var/lib/orca-feature, and place_state (below) keeps all four in a directory
# of it private to this user, with links to it at those paths, so a rebuild
# keeps them whatever the repo does with HOME. Without a usable volume they
# stay in HOME, as Orca has them. ORCA_STATE_VOLUME moves the volume; empty
# keeps everything in HOME.
STATE_VOLUME=${ORCA_STATE_VOLUME-/var/lib/orca-feature}
HOME_CFG="$HOME/.config/orca"
HOME_DATA="$HOME/.orca"
HOME_RUNTIME="$HOME/.local/share/orca-runtime"
HOME_WORKSPACES="$HOME/orca/workspaces"
# Set by hand, or inherited from the orca-serve that started the runtime this
# runs under (one of its terminals): used as they are.
OWN_CFG=${ORCA_USER_DATA_PATH:-}
OWN_RUNTIME=${ORCA_RUNTIME_ROOT:-}
CFG=${OWN_CFG:-$HOME_CFG}
RUNTIME_ROOT=${OWN_RUNTIME:-$HOME_RUNTIME}
PRIVATE=
if [ -n "$STATE_VOLUME" ] && [ -d "$STATE_VOLUME" ]; then
  PRIVATE="$(cd "$STATE_VOLUME" && pwd -P)/$(id -un 2>/dev/null || id -u)"
fi
LOG="$HOME/orca-serve.log"

port_open() { (exec 3<>"/dev/tcp/127.0.0.1/$PORT") 2>/dev/null; }

# What a runtime of this environment runs from, wherever its state is or was:
# the runtime install, and two places in the profile: .orca-remote, where an
# update started from a client puts the server it switches to, and
# orcad-artifacts, where the AppImage put the orcad it deployed. Orca is given
# the volume's paths as they are, so its processes name them, not the links in
# HOME.
runtime_paths() {
  local cfg
  printf '%s\n' "$RUNTIME_ROOT/" "$HOME_RUNTIME/" "$(readlink -m "$HOME_RUNTIME")/" ${PRIVATE:+"$PRIVATE/runtime/"}
  for cfg in "$CFG" "$HOME_CFG" "$(readlink -m "$HOME_CFG")" ${PRIVATE:+"$PRIVATE/config"}; do
    printf '%s\n' "$cfg/.orca-remote/" "$cfg/orcad-artifacts/"
  done
}

# The pids of this environment's runtime processes, or only those of the kinds
# given: the programs that are in a runtime themselves. One that merely names a
# runtime, such as the shell of an ssh session, isn't one. A server is
# made of a supervisor and orcad. The others outlive it on purpose: the daemon
# and terminal host (daemon-entry.js, orca-terminal-host), which hold the
# terminals and the agents in them, and the CLI those agents call.
runtime_pids() {
  local proc path kind i paths argv
  mapfile -t paths < <(runtime_paths | sort -u)
  in_runtime() {
    for path in "${paths[@]}"; do
      [[ $1 == "$path"* ]] && return 0
    done
    return 1
  }
  for proc in /proc/[0-9]*; do
    argv=()
    { mapfile -d '' -t argv <"$proc/cmdline"; } 2>/dev/null
    in_runtime "${argv[0]:-}" || continue
    # The script Node runs is its first argument in a runtime, after any flags.
    kind=other
    for ((i = 1; i < ${#argv[@]}; i++)); do
      in_runtime "${argv[i]}" || continue
      case "${argv[i]} ${argv[i + 1]:-}" in
        */orcad.js\ * | */orcad-server.js\ *) kind=orcad ;;
        */out/cli/index.js\ serve) kind=supervisor ;;
      esac
      break
    done
    case " ${*:-$kind} " in *" $kind "*) echo "${proc#/proc/}" ;; esac
  done
}

# signal_runtime <signal> [kinds]
signal_runtime() { runtime_pids "${@:2}" | xargs -r kill "-$1" 2>/dev/null; }

runtime_running() { [ -n "$(runtime_pids "$@")" ]; }

server_running() { runtime_running supervisor orcad; }

# Stops the server and leaves the terminals: the next server takes them over,
# from an older version too. TERM first, so orcad releases its instance lock
# cleanly, and to the supervisor only, which stops orcad itself. orcad gets one
# if it has no supervisor.
stop_server() {
  signal_runtime TERM supervisor
  sleep 0.5
  for _ in $(seq 1 30); do
    server_running || return 0
    runtime_running supervisor || signal_runtime TERM orcad
    sleep 0.5
  done
  signal_runtime 9 supervisor orcad
  sleep 1
}

# Stops everything that runs from a runtime, terminals included.
stop_runtime() {
  signal_runtime TERM
  for _ in $(seq 1 15); do
    port_open || break
    sleep 1
  done
  signal_runtime 9
  sleep 1
}

# Why the volume can't hold the state, or nothing if it can. It has to be
# mounted: state written to a bare directory goes with the container too, and
# a HOME that is a volume would have kept it. The mount point lets anyone
# create in it, like /tmp (install.sh, and a new volume starts as the image's
# directory), so this works whatever uid the remote user ends up with; the
# directory made in it is this user's alone.
volume_problem() {
  if [ -z "$PRIVATE" ] || ! mountpoint -q "$STATE_VOLUME"; then
    echo "no volume is mounted at $STATE_VOLUME"
  elif [ ! -e "$PRIVATE" ] && [ ! -L "$PRIVATE" ] && ! mkdir -m 700 "$PRIVATE" 2>/dev/null; then
    echo "can't create $PRIVATE"
  elif [ ! -d "$PRIVATE" ] || [ -L "$PRIVATE" ] || [ ! -O "$PRIVATE" ] ||
    ! chmod 700 "$PRIVATE" 2>/dev/null || [ ! -w "$PRIVATE" ]; then
    echo "$PRIVATE isn't a directory of this user's"
  fi
}

# Puts $1, a path in HOME, at $2 in the volume, with a link to it left at $1.
# A directory at $1 is state from before the volume (a HOME that was itself a
# volume), or from a start that couldn't use it. It moves in once, by way of
# $1.moving so an interrupted move picks up where it stopped. If the volume
# already has its own, that one wins and $1 is set aside, or removed when $3
# is "discard" (a runtime install, which is only a download).
into_volume() {
  local home=$1 vol=$2 aside
  rm -rf "$vol.partial"
  if [ -d "$home" ] && [ ! -L "$home" ]; then
    if [ ! -e "$vol" ]; then
      mv -T "$home" "$home.moving" || return 1
    elif [ "$3" = discard ]; then
      rm -rf "$home"
    else
      aside="$home.before-volume-$(date -u +%Y%m%dT%H%M%SZ)"
      mv -T "$home" "$aside" || return 1
      echo "orca-serve: $vol already has Orca's state, so $home is set aside as $aside" >&2
    fi
  fi
  if [ -d "$home.moving" ]; then
    if [ ! -e "$vol" ]; then
      if ! { cp -a "$home.moving" "$vol.partial" && mv -T "$vol.partial" "$vol"; }; then
        rm -rf "$vol.partial"
        mv -T "$home.moving" "$home"
        echo "orca-serve: couldn't move $home into $vol; it stays in HOME for now" >&2
        return 1
      fi
      echo "orca-serve: moved $home into $vol" >&2
    fi
    rm -rf "$home.moving"
  fi
  [ -d "$vol" ] || mkdir -m 700 "$vol" || return 1
  mkdir -p "${home%/*}" && ln -sfn "$vol" "$home"
}

# Keeps Orca's state in the volume when it can, else in HOME, saying so once.
# It moves directories, so with terminals running ($keep) state that isn't in
# place yet stays where they have it until a start without any.
place_state() {
  local why path
  [ -n "$STATE_VOLUME" ] || return 0
  if [ -n "$keep" ] && [ "$(readlink "$HOME_CFG")" != "$PRIVATE/config" ]; then
    return 0
  fi
  why=$(volume_problem)
  if [ -n "$why" ]; then
    echo "orca-serve: keeping Orca's state in $HOME, which a rebuild discards: $why" >&2
    # Links an earlier start made into the volume, which can't be used now.
    for path in "$HOME_CFG" "$HOME_DATA" "$HOME_RUNTIME" "$HOME_WORKSPACES"; do
      [ -L "$path" ] || continue
      case $(readlink "$path") in
        "$STATE_VOLUME"/* | "${PRIVATE:-/nonexistent}"/*) rm -f "$path" ;;
      esac
    done
    return 0
  fi
  # Orca has a setting for where its profile is, so it gets the volume's path.
  # Its credential directory is always ~/.orca, which is why the links are
  # there; the one at ~/.config/orca is for the orca CLI in a shell here.
  if [ -z "$OWN_CFG" ] && into_volume "$HOME_CFG" "$PRIVATE/config" keep; then
    CFG="$PRIVATE/config"
    export ORCA_USER_DATA_PATH="$CFG"
  fi
  into_volume "$HOME_DATA" "$PRIVATE/data" keep
  # Orca has no environment variable for its worktree directory. A host with
  # no override of its own uses ~/orca/workspaces, so the link goes there,
  # and worktrees survive a rebuild like the rest. Only that directory moves,
  # not the rest of ~/orca. Orca resolves the link when it makes a worktree,
  # so it and git record the volume's path; the link is what sends new ones
  # there. Checked against 1.4.284 on 2026-11-30.
  into_volume "$HOME_WORKSPACES" "$PRIVATE/workspaces" keep
  if [ -z "$OWN_RUNTIME" ] && into_volume "$HOME_RUNTIME" "$PRIVATE/runtime" discard; then
    RUNTIME_ROOT="$PRIVATE/runtime"
    export ORCA_RUNTIME_ROOT="$RUNTIME_ROOT"
  fi
}

# The runtime exited while booting. Its last words say why.
server_died() {
  echo "orca-serve: the runtime exited before it was serving; see $LOG" >&2
  grep -v '^[[:space:]]*$' "$LOG" 2>/dev/null | tail -n 5 | cut -c1-300 >&2
}

# Waits for the runtime started as process $1 to serve, for up to $2 seconds.
# One that isn't up by then is left alone: it may only be slow.
wait_for_server() {
  local deadline=$(( $(date +%s) + $2 ))
  while ! port_open; do
    kill -0 "$1" 2>/dev/null || { server_died; return 1; }
    if [ "$(date +%s)" -ge "$deadline" ]; then
      echo "orca-serve: the runtime isn't serving on :$PORT after ${2}s; see $LOG" >&2
      return 1
    fi
    sleep 0.5
  done
}

# A pairing offer from the runtime that's serving, printed to stdout as one line
# of JSON ({"value", "qr", "note"}) and nothing else, which is what Foreman's
# connect hook hands back. Orca makes it without restarting, and an offer that
# hasn't been used is the same one next time. It's a bearer secret: it goes to
# stdout only, never to stderr or the log.
print_offer() {
  local answer offer why qr=false note="In Orca, add a remote environment and paste this pairing code."
  local args=(pair --address "$OFFER_ADDRESS" --json)
  if [ "$1" = mobile ]; then
    args=(pair --mobile --address "$OFFER_ADDRESS" --json)
    qr=true note="Scan it with the Orca app on your phone."
  fi
  # Without what would send the orca CLI to a remote environment instead.
  answer=$(env -u ORCA_ENVIRONMENT -u ORCA_PAIRING_CODE ORCA_USER_DATA_PATH="$CFG" "$RUNTIME_ROOT/current/bin/orca-ide" "${args[@]}" 2>/dev/null 9>&-)
  if [[ $answer =~ \"pairingUrl\":\ *\"(orca://pair\?code=[A-Za-z0-9_-]+=*)\" ]]; then
    offer=${BASH_REMATCH[1]}
    printf '{"value":"%s","qr":%s,"note":"%s"}\n' "$offer" "$qr" "$note"
    return 0
  fi
  # An error has a message, and an offer Orca can't make has guidance.
  [[ $answer =~ \"(message|guidance)\":\ *\"(([^\"\\]|\\.)*)\" ]] && why=${BASH_REMATCH[2]}
  echo "orca-serve: Orca made no pairing offer${why:+: $why}" >&2
  return 1
}

# One start, stop or pairing at a time: two would kill each other's runtime
# and read each other's offer. Held until this exits, and closed (9>&-) for
# everything it leaves running.
mkdir -p "$STATE"
exec 9>"$STATE/lifecycle.lock"
if ! flock -w "${ORCA_LOCK_WAIT:-300}" 9; then
  echo "orca-serve: another orca-serve is still starting" >&2
  exit 1
fi

# A runtime that's running is on the port it was started with, unless this was
# told one. Looking for it on another would take it for an orphan. A restart or
# a pairing goes back to that port even if nothing is running.
if [ -z "$OWN_PORT" ] && [ -n "$(saved port)" ] && { [ -n "${1:-}" ] || runtime_running; }; then
  PORT=$(saved port)
  export ORCA_SERVE_PORT=$PORT
fi
if ! [[ $PORT =~ ^[1-9][0-9]{0,4}$ ]] || [ "$PORT" -gt 65535 ]; then
  echo "orca-serve: $PORT isn't a port" >&2
  exit 2
fi

pair=
case "${1:-}" in
  # --pair desktop|mobile: a pairing offer for another client (print_offer).
  # Starts the runtime first if nothing is serving.
  --pair)
    case "${2:-}" in
      desktop | mobile) pair=$2 ;;
      *) echo "usage: orca-serve --pair desktop|mobile" >&2; exit 2 ;;
    esac
    # Everything but the offer goes to stderr.
    exec 3>&1 1>&2
    ;;
  # Restarts the server as below, taking a staged update. Terminals and the
  # agents in them keep running; with --all they're stopped too. Use this
  # rather than pkill -f over ssh, which matches and kills the ssh session's
  # own shell, since the pattern is on its command line.
  --restart)
    if [ "$PORT" != "$(saved port)" ] && [ -n "$(saved port)" ] && runtime_running && port_open; then
      echo "orca-serve: something else is listening on :$PORT, so Orca can't move there" >&2
      exit 1
    fi
    if [ "${2:-}" != --all ] && port_open && ! runtime_running orcad; then
      # Orca's server died and something else has its port, or a later Orca
      # names its server's processes differently.
      echo "orca-serve: what's listening on :$PORT isn't an Orca server this can restart, so nothing was stopped; orca-serve --restart --all stops all of Orca, terminals included" >&2
      exit 1
    fi
    stop_server
    [ "${2:-}" != --all ] || stop_runtime
    if port_open; then
      echo "orca-serve: something else is listening on :$PORT, so Orca can't start" >&2
      exit 1
    fi
    ;;
esac

# The address clients reach the runtime at, advertised in pairing offers. In a
# Foreman environment that's its tailnet name, which the overlay sets as
# TS_HOSTNAME; if a client can't resolve short MagicDNS names, set the
# pairingAddress option or ORCA_PAIRING_ADDRESS to the FQDN
# (<slug>.<tailnet>.ts.net). Elsewhere 127.0.0.1, which pairs only through a
# port forward, rather than failing the lifecycle hook.
#
# PAIRING_ADDRESS is what a runtime started now advertises. A restart or a
# pairing keeps the one it was last started with, not this shell's guess.
# OFFER_ADDRESS is what --pair's offer has: with --pair, ORCA_PAIRING_ADDRESS is
# for that offer alone.
PAIRING_ADDRESS=${ORCA_DEFAULT_PAIRING_ADDRESS:-${TS_HOSTNAME:-}}
last=$(saved pairing-address)
if [ -n "$last" ] && { [ -n "${1:-}" ] || [ -z "$PAIRING_ADDRESS" ]; }; then
  PAIRING_ADDRESS=$last
fi
[ -n "$pair" ] || PAIRING_ADDRESS=${ORCA_PAIRING_ADDRESS:-$PAIRING_ADDRESS}
if [ -z "$PAIRING_ADDRESS" ]; then
  PAIRING_ADDRESS=127.0.0.1
  echo "orca-serve: no pairing address (pairingAddress option, ORCA_PAIRING_ADDRESS or TS_HOSTNAME); advertising 127.0.0.1" >&2
fi
OFFER_ADDRESS=${ORCA_PAIRING_ADDRESS:-$PAIRING_ADDRESS}

# The last thing every start does: nothing more, or the offer --pair is for.
finish() {
  [ -n "$pair" ] || exit 0
  print_offer "$pair" >&3
  exit
}

# Guard on the port rather than on a process name. postStartCommand runs on
# every container start, and a pgrep-based check both races a process that is
# still shutting down and happily believes a wedged process is healthy. The
# question that actually matters is whether something is serving on $PORT.
#
# bash's /dev/tcp rather than ss or netstat: neither ships in every image (slim
# bases often lack iproute2), and a missing tool makes the check
# fail open silently, which would start a second runtime on every container
# start rather than reporting a problem.
if port_open; then
  echo "orca runtime already listening on :$PORT"
  finish
fi

# A server that's still booting isn't listening yet: orcad takes several seconds
# to bind. If there is one, give it time before replacing it, or a second start
# during boot (a manual run right after postStart, say) kills it and starts
# over.
if server_running; then
  for _ in $(seq 1 "${ORCA_BOOT_WAIT:-30}"); do
    if port_open; then
      echo "orca runtime already listening on :$PORT"
      finish
    fi
    sleep 1
  done
  # Asking for an offer doesn't say it may stop the agents running in it.
  if [ -n "$pair" ]; then
    echo "orca-serve: Orca is running but not serving on :$PORT; orca-serve --restart restarts it" >&2
    exit 1
  fi
  stop_server
fi

# No server is running. Terminals may be: after a restart, or a server that died
# for good. The next server takes them over.
keep=
runtime_running && keep=1
place_state

# Every lock and socket a server keeps in the profile is stale: the Singleton*
# files, orcad's lock and its o-*.sock sockets. The profile is in the feature's
# volume (or a HOME that is one), so they outlive the container that wrote them.
# A rebuilt container shares the host's kernel, so orcad's lock even has the
# right boot id, and the dead process's pid can belong to something else by now:
# every launch then exits as if another server held the profile, and the server
# never comes up. This, and moving the state into the volume, is safe only
# because of the checks above.
rm -f "$CFG/SingletonLock" \
      "$CFG/SingletonSocket" \
      "$CFG/SingletonCookie" \
      "$CFG/orcad.lock" \
      "$CFG"/o-*.sock

# Install or update before starting. Nothing is serving, so this is the one
# point where switching versions can't split the server from the CLI it hands
# agents. Falls back to the installed version when GitHub is unreachable.
bash "$here/orca-install.sh" || {
  echo "no Orca runtime available; see the orca-install lines above" >&2
  exit 1
}
# The versioned path, not the `current` link, so the processes' argv names the
# version they run from and orca-install.sh won't prune it from under them.
RUNTIME=$(readlink -f "$RUNTIME_ROOT/current")

# Always supervised, and with no offer: --pair asks the running server for one,
# so no start has to put a live bearer secret in the log.
#
# The supervisor gives up after 6 failures in 15 minutes and refuses supervised
# starts until --force. That record is in the profile too, so it can be about a
# previous container's runtime, which held a lock this one didn't have. Nothing
# is running now, so this is a fresh start, and --force lets it try.
SERVE_ARGS=(--port "$PORT" --pairing-address "$PAIRING_ADDRESS" --supervise --force --no-pairing)
echo "$PAIRING_ADDRESS" >"$STATE/pairing-address"
echo "$PORT" >"$STATE/port"
echo "$VERSION" >"$STATE/version"

(umask 077 && : >>"$LOG") && chmod 600 "$LOG"

# 3>&-: under --pair, fd 3 is the caller's stdout, and a runtime holding it
# open would keep the caller waiting for the end of the offer. 9>&-: the lock.
# Orca's terminals inherit its environment, and an orca-serve in one should go
# by what the runtime was last started with, not first.
env -u ORCA_SERVE_PORT -u ORCA_PAIRING_ADDRESS setsid "$RUNTIME/bin/orca-ide" serve "${SERVE_ARGS[@]}" >"$LOG" 2>&1 </dev/null 3>&- 9>&- &
server=$!

echo "orca runtime $(basename "$RUNTIME") starting on :$PORT"
wait_for_server "$server" "${ORCA_SERVE_WAIT:-90}" || exit 1
finish
