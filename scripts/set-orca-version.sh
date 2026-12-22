#!/usr/bin/env bash
# Makes the checked-out orca feature install a given Orca version by default,
# so CI can test one. Does nothing for an empty version or "latest".
#
#   scripts/set-orca-version.sh 1.4.317
set -euo pipefail

version=${1:-}
[ -n "$version" ] && [ "$version" != latest ] || exit 0
[[ $version =~ ^[0-9]+(\.[0-9]+)*$ ]] || { echo "not an Orca version: $version" >&2; exit 2; }

json=$(cd "$(dirname "$0")/.." && pwd)/src/orca/devcontainer-feature.json
tmp=$(mktemp)
jq --arg v "$version" '.options.version.default = $v' "$json" >"$tmp"
mv "$tmp" "$json"
echo "testing Orca $version"
