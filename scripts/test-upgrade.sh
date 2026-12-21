#!/usr/bin/env bash
# Checks that an environment on feature 1.3.0, the last that ran Orca's
# AppImage, keeps its state when it's rebuilt with this one: pairings, repos,
# worktrees and saved credentials. x64 only, as 1.3.0 was. It can go once every
# environment has moved.
#
# 1.4.306 is the last Orca 1.3.0 can start: later ones exit at --no-sandbox.
#
# Uses the CLI version Foreman pins. Needs Docker and Node.
#
#   scripts/test-upgrade.sh
set -u

CLI="${DEVCONTAINER_CLI:-npx --yes @devcontainers/cli@0.89.0}"
REPO=$(cd "$(dirname "$0")/.." && pwd)
W=$(mktemp -d)
CLIENT_VOLUME=orca-upgrade-client-$$
id='' state=''

cleanup() {
  [ -z "$id" ] || docker rm -f "$id" >/dev/null 2>&1
  docker volume rm $state "$CLIENT_VOLUME" >/dev/null 2>&1
  rm -rf "$W"
}
trap cleanup EXIT

mkdir -p "$W/app/.devcontainer"
cp -R "$REPO/src/orca" "$W/app/.devcontainer/orca"
# use <features JSON>: the project, with those features. The client's HOME is a
# volume of the test's own, so it outlives the container like the feature's.
use() {
  cat >"$W/app/.devcontainer/devcontainer.json" <<JSON
{
  "name": "orca-upgrade-check",
  "image": "mcr.microsoft.com/devcontainers/javascript-node:22-bookworm",
  "remoteUser": "node",
  "mounts": [{ "source": "$CLIENT_VOLUME", "target": "/orca-client", "type": "volume" }],
  "features": $1
}
JSON
}
# up <name> [devcontainer up args]
up() {
  local name=$1
  shift
  echo "devcontainer up: $name"
  $CLI up --workspace-folder "$W/app" "$@" >"$W/$name.json" 2>"$W/$name.log"
  rc=$?
  id=$(grep -o '"containerId":"[^"]*"' "$W/$name.json" | head -1 | cut -d'"' -f4)
  [ -n "$id" ] || { tail -30 "$W/$name.log"; exit 1; }
}

pass=0 fail=0
check() {
  if eval "$2"; then pass=$((pass + 1)); echo "ok   $1"
  else fail=$((fail + 1)); echo "FAIL $1"; fi
}
app() { docker exec -u node -w /workspaces/app "$id" bash -c "$1"; }
within() {
  for _ in $(seq 1 "$1"); do eval "$2" && return 0; sleep 1; done
  return 1
}
serving() { app '(exec 3<>/dev/tcp/127.0.0.1/6768) 2>/dev/null'; }
client() { app "HOME=/orca-client orca $1 --environment self ${2:-}" 2>/dev/null; }
connected() { client status | grep -q 'ConnectionState: connected'; }

# One call on Orca's local socket, for what its CLI has no command for.
cat >"$W/app/rpc.js" <<'EOF_RPC'
const net = require("net"), fs = require("fs"), os = require("os");
const [method, params] = process.argv.slice(2);
const runtime = JSON.parse(fs.readFileSync(os.homedir() + "/.config/orca/orca-runtime.json"));
const socket = net.connect(runtime.transports.find((t) => t.kind === "unix").endpoint);
const call = { id: "1", authToken: runtime.authToken, method };
if (params) call.params = JSON.parse(params);
socket.write(JSON.stringify(call) + "\n");
let seen = "";
socket.on("data", (data) => {
  seen += data;
  for (const line of seen.split("\n").slice(0, -1)) {
    const answer = JSON.parse(line);
    if (answer._keepalive) continue;
    console.log(JSON.stringify(answer.result ?? answer));
    process.exit();
  }
});
setTimeout(() => process.exit(1), 30000);
EOF_RPC
rpc() { app "node rpc.js $1 '${2:-}'"; }

# --- Feature 1.3.0, with the AppImage -----------------------------------------

use '{ "ghcr.io/ntodd/devcontainer-features/orca:1.3.0": { "version": "1.4.306" } }'
up before
state=$(docker inspect -f '{{ range .Mounts }}{{ if eq .Destination "/var/lib/orca-feature" }}{{ .Name }}{{ end }}{{ end }}' "$id")
check "feature 1.3.0 serves 1.4.306 from its AppImage" \
  'within 120 serving && app "[ -x ~/.local/share/orca-runtime/1.4.306/AppRun ]"'
docker exec -u root "$id" chown node: /orca-client

code=$(app 'orca-serve --pair desktop' 2>/dev/null | grep -o 'orca://pair?code=[A-Za-z0-9_=-]*')
app "HOME=/orca-client orca environment add --name self --pairing-code '$code'" >/dev/null 2>&1
# 1.3.0 restarts Orca supervised once a client has used its offer.
check "a client pairs" 'within 120 connected && within 120 "app \"pgrep -f -- --supervise\" >/dev/null" && within 120 connected'
app 'git init -q -b main repo && git -C repo -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m init'
client "repo add" "--path /workspaces/app/repo" >/dev/null
check "it registers a repo" 'within 30 "client \"repo list\" | grep -q /workspaces/app/repo"'
client "worktree create" "--repo path:/workspaces/app/repo --name task --no-parent --setup skip" >/dev/null
WT=/var/lib/orca-feature/node/workspaces/repo/task
check "it makes a worktree" 'app "[ -d $WT ]"'
app "echo wip >$WT/uncommitted"
# The status has apiKeyUnreadable too if the key it saved doesn't open.
rpc accounts.deepseekSaveApiKey '{"apiKey":"sk-not-a-key"}' >/dev/null
key=$(rpc accounts.deepseekCredentialsStatus)
echo "credential: $key"
check "it saves a credential" '[[ $key == *"\"apiKeyConfigured\":true"* && $key != *Unreadable* ]]'
keypair=$(app 'sha256sum ~/.config/orca/orca-e2ee-keypair.json')
sealing=$(app 'sha256sum ~/.orca/orcad-secret-store-*.json')

# --- Rebuilt with this version --------------------------------------------------

use '{ "./orca": {} }'
old=$id
up after --remove-existing-container
check "the rebuild succeeds, in a new container on the same volume" \
  '[ "$rc" = 0 ] && [ "$id" != "$old" ] && docker inspect -f "{{ json .Mounts }}" "$id" | grep -q "\"$state\""'
check "Orca's server build serves" 'within 120 serving && app "[ -f ~/.local/share/orca-runtime/current/orcad/orcad-server.js ]"'
check "the AppImage install is gone" 'app "! ls -d ~/.local/share/orca-runtime/*/AppRun ~/.config/orca/orcad-artifacts" 2>/dev/null'
check "the same E2EE keypair" '[ "$(app "sha256sum ~/.config/orca/orca-e2ee-keypair.json")" = "$keypair" ]'
check "the same credential key, which still opens" \
  '[ "$(app "sha256sum ~/.orca/orcad-secret-store-*.json")" = "$sealing" ] && ! app "grep -q \"cannot unseal\" ~/orca-serve.log"'
after=$(rpc accounts.deepseekCredentialsStatus)
echo "credential: $after"
check "the saved credential still opens" '[[ $after == *"\"apiKeyConfigured\":true"* && $after != *Unreadable* ]]'
check "the client connects without pairing again" 'within 120 connected'
check "its repo is still registered" 'client "repo list" | grep -q /workspaces/app/repo'
check "the worktree is there, uncommitted work and all" 'app "grep -qx wip $WT/uncommitted"'
check "Orca still lists it" 'within 60 "client \"worktree list\" --json | grep -q \"\\\"path\\\": *\\\"$WT\\\"\""'
check "a second client can pair" 'app "orca-serve --pair desktop" 2>/dev/null | grep -q "^{\"value\":\"orca://pair?code="'

[ "$fail" = 0 ] || for log in before after; do echo "--- $log"; tail -n 30 "$W/$log.log"; done
echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
