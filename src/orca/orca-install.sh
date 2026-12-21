#!/usr/bin/env bash
# Install or update this environment's Orca runtime in ORCA_RUNTIME_ROOT, which
# orca-serve points at the feature's volume (else ~/.local/share/orca-runtime),
# so a new Orca release takes a restart rather than an image rebuild, and a
# rebuild doesn't download it again.
#
# Tracks the latest GitHub release, which is what the Mac auto-updates to.
# ORCA_VERSION holds a specific version instead (say, while a release is bad).
# Each version is unpacked side by side under $ROOT/<version>, and
# $ROOT/current points at the one the runtime starts from.
#
# This installs Orca's server build (orca-server-linux-<arch>.tar.gz): orcad,
# its own Node and the orca-ide CLI, without the desktop app. Releases have had
# one since 1.4.256.
#
# `current` only moves while nothing is serving on ORCA_SERVE_PORT. The running
# server and the CLI agents call have to be the same build, so an update found
# while the runtime is up is staged and taken on the next start.
#
# Never blocks startup on the network: if GitHub can't be reached, or a download
# fails its checksum, the installed version keeps serving. It exits non-zero
# only when nothing is installed to fall back on.
#
# Going back to an older version is refused unless ORCA_ALLOW_DOWNGRADE=1: newer
# builds migrate profile state to SQLite, which older ones can't read.
set -uo pipefail

# The feature's options (written by install.sh next to this script) are the
# defaults; environment variables override them.
here=$(dirname "$(readlink -f "$0")")
# shellcheck source=/dev/null
[ -r "$here/options" ] && . "$here/options"
# In its terminals, Orca sets ORCA_VERSION to its own build (0.1.0+<hash>).
case ${ORCA_VERSION:-} in *+*) ORCA_VERSION= ;; esac
ORCA_VERSION="${ORCA_VERSION:-${ORCA_DEFAULT_VERSION:-}}"
[ "$ORCA_VERSION" = latest ] && ORCA_VERSION=

ROOT="${ORCA_RUNTIME_ROOT:-$HOME/.local/share/orca-runtime}"
RELEASES="${ORCA_RELEASE_BASE:-https://github.com/stablyai/orca/releases}"
PORT="${ORCA_SERVE_PORT:-${ORCA_DEFAULT_PORT:-6768}}"
KEEP=2 # the newest two: current plus one to roll back to
OLDEST=1.4.256 # the first release with a server build

# Orca runs on a Node of its own, which can't load what a repo's NODE_OPTIONS
# may ask for. Handed over under the name Orca's own launchers use.
if [ -n "${NODE_OPTIONS:-}" ]; then
  export ORCA_NODE_OPTIONS=$NODE_OPTIONS
  unset NODE_OPTIONS
fi

log() { echo "orca-install: $*" >&2; }

mkdir -p "$ROOT"
exec 9>"$ROOT/.lock"
flock -w 900 9 || { log "timed out waiting for another install to finish"; exit 1; }
had_appimage=$(find "$ROOT" -mindepth 2 -maxdepth 2 -name AppRun 2>/dev/null)
rm -rf "$ROOT"/.tmp-* # left by an install that was killed; safe under the lock

current=$(readlink "$ROOT/current" 2>/dev/null || true)
current=${current##*/}

# A server build this machine can run. It has a Node of its own, so one in a
# volume that has moved to the other architecture isn't it.
arch=
installed() {
  [ -x "$ROOT/$1/bin/orca-ide" ] && grep -qs "^target linux-$arch-" "$ROOT/$1/VERSION"
}

# The installed versions, oldest first.
versions() {
  find "$ROOT" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | grep -E '^[0-9]+(\.[0-9]+)*$' | sort -V
}

# An unpacked AppImage, which is what this feature installed before 1.4.0. The
# image no longer has the libraries it needs, so it's never served from.
appimage() { [ -e "$ROOT/$1/AppRun" ]; }

serving() { (exec 3<>"/dev/tcp/127.0.0.1/$PORT") 2>/dev/null; }

newer() { [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -1)" = "$1" ] && [ "$1" != "$2" ]; }

switch_to() {
  ln -sfn "$1" "$ROOT/current.new" && mv -T "$ROOT/current.new" "$ROOT/current"
  log "switched to $1${current:+ from $current}"
}

# Keep serving what's installed if there is anything; otherwise fail.
give_up() {
  local newest
  log "$1"
  if [ -n "$current" ] && installed "$current"; then
    log "keeping $current"
    exit 0
  fi
  # A build that was downloaded and never switched to, which an interrupted
  # start leaves.
  newest=$(versions | while read -r v; do installed "$v" && echo "$v"; done | tail -1)
  if [ -n "$newest" ] && ! { [ -n "$current" ] && newer "$current" "$newest"; } && ! serving; then
    switch_to "$newest"
    exit 0
  fi
  log "no Orca runtime installed to fall back on"
  exit 1
}

# --- Resolve the target version ----------------------------------------------

case $(uname -m) in
  x86_64 | amd64) arch=x64 ;;
  aarch64 | arm64) arch=arm64 ;;
  *) give_up "Orca has no server build for $(uname -m)" ;;
esac

if [ -n "$ORCA_VERSION" ]; then
  version=$ORCA_VERSION
else
  # The desktop app's update manifest, which names the latest version.
  info_url="$RELEASES/latest/download/latest-linux.yml"
  info=$(curl -fsSL --max-time 30 "$info_url" 2>/dev/null) || give_up "could not fetch $info_url"
  version=$(awk '/^version:/ { gsub(/["'\'']/, "", $2); print $2; exit }' <<<"$info")
  [ -n "$version" ] || give_up "no version in $info_url"
fi

if [ -n "$current" ] && newer "$current" "$version" && [ -z "${ORCA_ALLOW_DOWNGRADE:-}" ]; then
  log "refusing to downgrade from $current to $version: newer builds migrate"
  log "profile state that older ones can't read. ORCA_ALLOW_DOWNGRADE=1 overrides."
  version=$current
fi
if newer "$OLDEST" "$version"; then
  give_up "Orca $version has no server build; the oldest this feature can run is $OLDEST"
fi

# --- Download, verify and unpack ---------------------------------------------

if ! installed "$version"; then
  tmp=$(mktemp -d "$ROOT/.tmp-$version.XXXXXX")
  trap 'rm -rf "$tmp"' EXIT

  # Both by tag, not latest/: a release published since the lookup above would
  # otherwise swap the build out from under its checksum.
  file="orca-server-linux-$arch.tar.gz"
  release="$RELEASES/download/v$version"
  sums=$(curl -fsSL --max-time 30 "$release/orca-server-sha256sums.txt" 2>/dev/null) ||
    give_up "could not fetch the checksums for $version"
  want=$(awk -v f="$file" '$2 == f || $2 == "*" f { print $1; exit }' <<<"$sums")
  [ -n "$want" ] || give_up "no checksum for $file in $version"

  log "downloading $version"
  curl -fsSL --retry 3 --max-time 900 -o "$tmp/$file" "$release/$file" ||
    give_up "download of $version failed"
  got=$(sha256sum "$tmp/$file" | cut -d' ' -f1)
  [ "$want" = "$got" ] || give_up "checksum mismatch for $version, discarding it"

  # One directory in the tarball, named after the version and architecture.
  mkdir "$tmp/unpacked"
  tar -xzf "$tmp/$file" --no-same-owner --strip-components=1 -C "$tmp/unpacked" &&
    [ -x "$tmp/unpacked/bin/orca-ide" ] || give_up "could not unpack $version"
  rm -rf "${ROOT:?}/$version"
  mv "$tmp/unpacked" "$ROOT/$version" || give_up "could not move $version into place"
  log "installed $version"
fi

# --- Switch -------------------------------------------------------------------

if [ "$version" = "$current" ]; then
  log "$current is current"
elif serving; then
  log "staged $version; the runtime on :$PORT stays on $current until it restarts"
else
  switch_to "$version"
  current=$version
fi

# --- CLI on PATH ---------------------------------------------------------------

# Serve doesn't put its CLI on PATH, and agents and the Orca skills need it (the
# skills look for orca-ide, then orca). Linked through `current`, so the CLI
# changes version exactly when the server does. A regular file is left alone:
# that's a launcher something else wrote.
bin="$HOME/.local/bin"
mkdir -p "$bin"
for name in orca-ide orca; do
  if [ -L "$bin/$name" ] || [ ! -e "$bin/$name" ]; then
    ln -sfn "$ROOT/current/bin/orca-ide" "$bin/$name"
  fi
done

# --- Orca skills ---------------------------------------------------------------

# So agents in here use `orca worktree create` and Orca terminals rather than raw
# git worktrees, which Orca hides. Matched to the build, so redone on a switch.
# Best effort: retried on the next start if the network fails. The
# record of it is in HOME, with the skills: the runtime can outlive HOME (in
# the feature's volume), and a new HOME needs them again.
skills_mark="$HOME/.local/state/orca-feature/skills-version"
if [ "$(cat "$skills_mark" 2>/dev/null)" != "$current" ]; then
  if "$ROOT/current/bin/orca-ide" skills install \
    --skill orca-cli --skill orchestration --agent claude-code,codex; then
    mkdir -p "${skills_mark%/*}" && echo "$current" >"$skills_mark"
  else
    log "skills install failed; will retry on the next start"
  fi
fi

# --- Prune ---------------------------------------------------------------------

# Each version is ~180 MB. Keep the newest $KEEP, current, and anything a process
# is still running from (their command lines carry the versioned path). An
# AppImage install goes once there's a server build to run instead.
if command -v pgrep >/dev/null; then
  mapfile -t all < <(versions)
  for ((i = 0; i < ${#all[@]}; i++)); do
    v=${all[$i]}
    [ "$v" = "$current" ] && continue
    [ "$i" -lt $((${#all[@]} - KEEP)) ] || appimage "$v" || continue
    pgrep -f -- "$ROOT/$v/" >/dev/null && continue
    rm -rf "${ROOT:?}/$v" && log "removed $v"
  done
fi

# The orcad the AppImage deployed into the profile (~200 MB), which nothing uses
# once there's a server build. Only on that move: Orca can make a directory
# there again for its own downloads.
if [ -n "$had_appimage" ] && installed "$current" && ! serving; then
  rm -rf "${ORCA_USER_DATA_PATH:-$HOME/.config/orca}/orcad-artifacts"
fi

exit 0
