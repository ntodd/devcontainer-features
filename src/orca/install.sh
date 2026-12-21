#!/bin/sh
# Installs the orca feature at image build time (as root).
#
# Orca itself isn't installed here. orca-serve installs and updates it in the
# remote user's home on every start (see orca-install.sh), so a new Orca release
# takes a restart rather than an image rebuild. This script installs what that
# needs:
#
#   - what the scripts use that slim images don't carry: curl, procps
#     (pgrep/pkill) and util-linux. Orca's server build brings its own Node
#     and needs no other libraries.
#   - orca-serve and orca-install under /usr/local/share/orca-feature, with
#     orca-serve on PATH
#   - orca and orca-ide on PATH, pointing into the remote user's install
#   - the state volume's mount point, and /etc/machine-id kept in it
#   - Foreman's connect hook, so a Foreman environment's page can pair Orca
#     clients (inert anywhere else)
set -eu

VERSION=${VERSION:-latest}
PORT=${PORT:-6768}
PAIRINGADDRESS=${PAIRINGADDRESS:-}

share=/usr/local/share/orca-feature
here=$(cd "$(dirname "$0")" && pwd)

if ! command -v apt-get >/dev/null 2>&1; then
  echo "orca feature: needs a Debian or Ubuntu image (no apt-get here)" >&2
  exit 1
fi

# --- packages ---------------------------------------------------------------

export DEBIAN_FRONTEND=noninteractive
apt-get update -y

apt-get install -y --no-install-recommends ca-certificates curl procps util-linux
apt-get clean
rm -rf /var/lib/apt/lists/*

# --- state volume -----------------------------------------------------------

# The feature mounts a volume per environment here, and orca-serve keeps Orca's
# profile, credentials and runtime install in it, in a directory private to
# the remote user, so a rebuild keeps them whatever the repo does with HOME.
# A new volume starts as a copy of this directory, mode included. Anyone may
# create in it, like /tmp, because the remote user's uid is only settled after
# this (updateRemoteUserUID).
state=/var/lib/orca-feature
mkdir -p "$state"
chmod 1777 "$state"

# Orca seals the credentials it saves with a key mixed with /etc/machine-id. An
# image may have none, and one a package generates changes whenever its layer
# is rebuilt, so saved credentials would no longer open. Keep the id in the
# state volume instead: a new volume starts with this one, and keeps it from
# then on. Without the volume, /etc/machine-id reads this copy.
if [ ! -L /etc/machine-id ]; then
  if ! grep -Eqsx '[0-9a-f]{32}' /etc/machine-id; then
    tr -d '-' </proc/sys/kernel/random/uuid >/etc/machine-id
  fi
  install -m 0444 /etc/machine-id "$state/machine-id"
  ln -sf "$state/machine-id" /etc/machine-id
fi

# --- scripts ----------------------------------------------------------------

mkdir -p "$share"
install -m 0755 "$here/orca-serve.sh" "$share/orca-serve.sh"
install -m 0755 "$here/orca-install.sh" "$share/orca-install.sh"
ln -sf "$share/orca-serve.sh" /usr/local/bin/orca-serve

# Foreman runs connect.d/<name> in an environment to list and run its actions
# (here, pairing another Orca client). Nothing else reads it.
mkdir -p /usr/local/share/foreman/connect.d
install -m 0755 "$here/foreman-connect.sh" /usr/local/share/foreman/connect.d/orca

# Options the scripts read at runtime as defaults. A repo sets these, so each
# value is single-quoted for sourcing.
quote() {
  printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}
{
  printf 'ORCA_DEFAULT_VERSION=%s\n' "$(quote "$VERSION")"
  printf 'ORCA_DEFAULT_PORT=%s\n' "$(quote "$PORT")"
  printf 'ORCA_DEFAULT_PAIRING_ADDRESS=%s\n' "$(quote "$PAIRINGADDRESS")"
} >"$share/options"
chmod 0644 "$share/options"

# --- CLI on PATH --------------------------------------------------------------

# Agents and the Orca skills call `orca-ide`, then `orca`. /usr/local/bin is on
# every PATH, unlike ~/.local/bin, which orca-install.sh also links. These
# dangle until orca-serve installs Orca on the first start. A real file already
# at either name is left alone.
target="${_REMOTE_USER_HOME:-/root}/.local/share/orca-runtime/current/bin/orca-ide"
for name in orca-ide orca; do
  if [ -L "/usr/local/bin/$name" ] || [ ! -e "/usr/local/bin/$name" ]; then
    ln -sfn "$target" "/usr/local/bin/$name"
  fi
done
