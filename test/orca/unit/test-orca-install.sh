#!/usr/bin/env bash
# Unit tests for src/orca/orca-install.sh, against fake releases served over
# file:// so they run offline and in seconds. Linux only, like the script, and
# needs python3 and openssl:
#
#   bash test/orca/unit/test-orca-install.sh
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
SUT="$HERE/../../../src/orca/orca-install.sh"
W=$(mktemp -d)
trap 'kill $(jobs -p) 2>/dev/null; rm -rf "$W"' EXIT

REL="$W/releases"
export ORCA_RELEASE_BASE="file://$REL"
export ORCA_RUNTIME_ROOT="$W/root"
export ORCA_SERVE_PORT=47123
export SKILLS_LOG="$W/skills.log"
export HOME="$W/home"
ROOT=$ORCA_RUNTIME_ROOT
BIN="$HOME/.local/bin"
: >"$SKILLS_LOG"

pass=0 fail=0
check() {
  if eval "$2"; then pass=$((pass + 1)); echo "ok   $1"
  else fail=$((fail + 1)); echo "FAIL $1"; sed 's/^/     | /' "$W/out" 2>/dev/null; fi
}

# A fake server build: like the real one, a tarball with one directory, holding
# bin/orca-ide, and a line in the release's checksum file. Its orca-ide records
# every call so the skills step can be checked.
arch=$(uname -m)
case $arch in x86_64) arch=x64 ;; aarch64) arch=arm64 ;; esac
make_release() {
  local v=$1 a=${2:-$arch} d="$REL/download/v$1" dir="orca-server-$1-linux-${2:-$arch}"
  mkdir -p "$d" "$W/build/$dir/bin"
  printf '#!/bin/sh\necho "%s $*" >>"$SKILLS_LOG"\necho "${NODE_OPTIONS:-none} ${ORCA_NODE_OPTIONS:-none}" >"$SKILLS_LOG.node"\n' "$v" >"$W/build/$dir/bin/orca-ide"
  echo "$a" >"$W/build/$dir/ARCH"
  printf 'orca %s\ntarget linux-%s-glibc\n' "$v" "$a" >"$W/build/$dir/VERSION"
  chmod +x "$W/build/$dir/bin/orca-ide"
  tar czf "$d/orca-server-linux-$a.tar.gz" -C "$W/build" "$dir"
  (cd "$d" && sha256sum orca-server-linux-*.tar.gz >orca-server-sha256sums.txt)
  printf 'version: %s\npath: orca-linux.AppImage\nsha512: x\n' "$v" >"$d/latest-linux.yml"
}
# What an install from before the server build looks like: an unpacked AppImage.
make_appimage_install() {
  mkdir -p "$ROOT/$1/resources/bin"
  printf '#!/bin/sh\n' | tee "$ROOT/$1/AppRun" >"$ROOT/$1/resources/bin/orca-ide"
  chmod +x "$ROOT/$1/AppRun" "$ROOT/$1/resources/bin/orca-ide"
  ln -sfn "$1" "$ROOT/current"
}
set_latest() { mkdir -p "$REL/latest/download" && cp "$REL/download/v$1/latest-linux.yml" "$REL/latest/download/"; }
current() { local r; r=$(readlink "$ROOT/current" 2>/dev/null); echo "${r##*/}"; }
run() { bash "$SUT" >"$W/out" 2>&1; echo $? >"$W/rc"; }
rc() { cat "$W/rc"; }
skill_runs() { wc -l <"$SKILLS_LOG" | tr -d ' '; }
listen() {
  python3 -c "import socket,time
s=socket.socket(); s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1)
s.bind(('127.0.0.1',${1:-$ORCA_SERVE_PORT})); s.listen(); time.sleep(120)" &
  LPID=$!
  sleep 0.5
}
unlisten() { kill "$LPID"; wait "$LPID" 2>/dev/null; }

# 1. Nothing installed and no release reachable: there's nothing to serve.
run
check "fails with nothing installed and no release" '[ "$(rc)" != 0 ] && [ -z "$(current)" ]'

# 2. Fresh install of the latest release, plus the Orca skills.
make_release 2.0.0 && set_latest 2.0.0
run
check "installs latest" '[ "$(rc)" = 0 ] && [ "$(current)" = 2.0.0 ] && [ -x "$ROOT/2.0.0/bin/orca-ide" ]'
check "installs skills for the new version" \
  'grep -qx "2.0.0 skills install --skill orca-cli --skill orchestration --agent claude-code,codex" "$SKILLS_LOG"'

check "links orca-ide and orca onto PATH" \
  '[ "$(readlink -f "$BIN/orca-ide")" = "$ROOT/2.0.0/bin/orca-ide" ] && [ "$(readlink -f "$BIN/orca")" = "$ROOT/2.0.0/bin/orca-ide" ]'

# 3. Up to date: no re-extract, no second skills install.
touch "$ROOT/2.0.0/marker"
run
check "leaves an up-to-date install alone" '[ "$(rc)" = 0 ] && [ -e "$ROOT/2.0.0/marker" ] && [ "$(skill_runs)" = 1 ]'

# 4. Newer release, runtime stopped: switch to it.
make_release 2.1.0 && set_latest 2.1.0
run
check "switches to a newer release when not serving" '[ "$(rc)" = 0 ] && [ "$(current)" = 2.1.0 ]'
check "CLI links follow the switch" '[ "$(readlink -f "$BIN/orca-ide")" = "$ROOT/2.1.0/bin/orca-ide" ]'
check "reinstalls skills after switching" '[ "$(skill_runs)" = 2 ] && tail -1 "$SKILLS_LOG" | grep -q "^2.1.0 "'

# 4b. A launcher something else wrote is left alone.
rm "$BIN/orca" && echo '# not ours' >"$BIN/orca"
run
check "leaves a foreign ~/.local/bin/orca alone" '[ "$(cat "$BIN/orca")" = "# not ours" ]'

# 5. Newer release while the runtime is serving: stage it, don't switch.
make_release 2.2.0 && set_latest 2.2.0
listen
run
check "stages without switching while serving" \
  '[ "$(rc)" = 0 ] && [ "$(current)" = 2.1.0 ] && [ -x "$ROOT/2.2.0/bin/orca-ide" ] && grep -qi staged "$W/out"'
check "no skills install for a staged version" '[ "$(skill_runs)" = 2 ]'
unlisten

# 6. Next start: switch to the staged version without downloading it again.
rm "$REL/download/v2.2.0/orca-server-linux-$arch.tar.gz"
run
check "switches to a staged version without downloading" '[ "$(rc)" = 0 ] && [ "$(current)" = 2.2.0 ]'

# 7. Prune to the newest two.
check "prunes old versions" '[ ! -e "$ROOT/2.0.0" ] && [ -d "$ROOT/2.1.0" ]'

# 8. A version something is still running from isn't pruned.
make_release 2.3.0 && set_latest 2.3.0
bash -c 'exec -a "$0" sleep 60' "$ROOT/2.1.0/bin/orca-ide" &
SPID=$!
sleep 0.3
run
check "keeps a version that is still running" '[ "$(current)" = 2.3.0 ] && [ -d "$ROOT/2.1.0" ] && [ -d "$ROOT/2.2.0" ]'
kill "$SPID"; wait "$SPID" 2>/dev/null

# 9. Checksum mismatch: keep serving the installed version.
make_release 2.4.0 && echo corrupt >>"$REL/download/v2.4.0/orca-server-linux-$arch.tar.gz" && set_latest 2.4.0
run
check "rejects a bad checksum and keeps current" \
  '[ "$(rc)" = 0 ] && [ "$(current)" = 2.3.0 ] && [ ! -e "$ROOT/2.4.0" ] && grep -qi checksum "$W/out"'

# 10. GitHub unreachable: keep serving the installed version.
rm -rf "$REL/latest"
run
check "keeps current when the release can't be fetched" '[ "$(rc)" = 0 ] && [ "$(current)" = 2.3.0 ]'

# 11. Pinning an older version is refused: newer builds migrate profile state.
ORCA_VERSION=2.2.0 run
check "refuses a downgrade" '[ "$(rc)" = 0 ] && [ "$(current)" = 2.3.0 ] && grep -qi downgrade "$W/out"'

# 12. ...unless explicitly allowed.
ORCA_VERSION=2.2.0 ORCA_ALLOW_DOWNGRADE=1 run
check "downgrades when allowed" '[ "$(rc)" = 0 ] && [ "$(current)" = 2.2.0 ]'

# 13. No temp directories left behind.
check "cleans up temp dirs" '! ls -d "$ROOT"/.tmp-* >/dev/null 2>&1'

# 14. Feature options: the feature writes an options file next to the script.
# The version option applies when ORCA_VERSION is unset...
mkdir -p "$W/feat" && cp "$SUT" "$W/feat/orca-install.sh"
printf "ORCA_DEFAULT_VERSION='2.3.0'\nORCA_DEFAULT_PORT='6768'\n" >"$W/feat/options"
bash "$W/feat/orca-install.sh" >"$W/out" 2>&1
check "uses the version option" '[ "$(current)" = 2.3.0 ]'

# 15. ...and ORCA_VERSION overrides it.
ORCA_VERSION=2.2.0 ORCA_ALLOW_DOWNGRADE=1 bash "$W/feat/orca-install.sh" >"$W/out" 2>&1
check "ORCA_VERSION overrides the option" '[ "$(current)" = 2.2.0 ]'

# In a terminal of Orca's, ORCA_VERSION is Orca's own build, not a release.
ORCA_VERSION=0.1.0+913a6411c676 run
check "ignores the ORCA_VERSION Orca sets in its terminals" '[ "$(rc)" = 0 ] && ! grep -q "0.1.0" "$W/out"'

# 16. "latest" tracks the latest release, and the port option decides whether
# the runtime is serving: here it is, so the update is only staged.
make_release 2.5.0 && set_latest 2.5.0
printf "ORCA_DEFAULT_VERSION='latest'\nORCA_DEFAULT_PORT='47124'\n" >"$W/feat/options"
listen 47124
env -u ORCA_SERVE_PORT bash "$W/feat/orca-install.sh" >"$W/out" 2>&1
check "'latest' option stages the latest release, using the port option" \
  '[ "$(current)" = 2.2.0 ] && [ -x "$ROOT/2.5.0/bin/orca-ide" ] && grep -q ":47124" "$W/out"'
unlisten

# 17. A rebuilt container keeps the runtime install (in the feature's volume)
#     but gets a new HOME, without the skills: they're installed again, once.
run
before=$(skill_runs)
rm -rf "$HOME"
run
check "reinstalls skills into a new HOME" '[ "$(skill_runs)" = $((before + 1)) ]'
run
check "and only once" '[ "$(skill_runs)" = $((before + 1)) ]'

# 18. Each architecture gets its own build.
other=arm64; [ "$arch" = arm64 ] && other=x64
make_release 2.6.0 "$arch" && make_release 2.6.0 "$other" && set_latest 2.6.0
run
check "installs this machine's build" '[ "$(current)" = 2.6.0 ] && [ "$(cat "$ROOT/2.6.0/ARCH")" = "$arch" ]'
mkdir -p "$W/fakebin"
for m in x86_64 aarch64; do
  printf '#!/bin/sh\necho %s\n' "$m" >"$W/fakebin/uname" && chmod +x "$W/fakebin/uname"
  rm -rf "$W/root-$m"
  PATH="$W/fakebin:$PATH" ORCA_RUNTIME_ROOT="$W/root-$m" run
done
check "x86_64 is x64, aarch64 is arm64" \
  '[ "$(cat "$W/root-x86_64/2.6.0/ARCH")" = x64 ] && [ "$(cat "$W/root-aarch64/2.6.0/ARCH")" = arm64 ]'
printf '#!/bin/sh\necho riscv64\n' >"$W/fakebin/uname"
PATH="$W/fakebin:$PATH" ORCA_RUNTIME_ROOT="$W/root-other" run
check "says so on an architecture Orca doesn't build for" '[ "$(rc)" != 0 ] && grep -q riscv64 "$W/out"'

# 19. A checksum file that doesn't list the build isn't a pass.
make_release 2.7.0 && set_latest 2.7.0
sed -i "s/orca-server-linux-$arch/orca-server-linux-none/" "$REL/download/v2.7.0/orca-server-sha256sums.txt"
run
check "refuses a build with no checksum" '[ "$(rc)" = 0 ] && [ "$(current)" = 2.6.0 ] && [ ! -e "$ROOT/2.7.0" ]'
make_release 2.7.0

# 20. A version from before there was a server build can't be installed.
rm -rf "$W/root-old"
ORCA_RUNTIME_ROOT="$W/root-old" ORCA_VERSION=1.4.255 run
check "refuses versions before 1.4.256" '[ "$(rc)" != 0 ] && grep -q "1.4.256" "$W/out" && [ ! -e "$W/root-old/1.4.255" ]'
make_release 1.4.256
ORCA_RUNTIME_ROOT="$W/root-old" ORCA_VERSION=1.4.256 run
check "but not 1.4.256 itself" '[ "$(rc)" = 0 ] && [ -x "$W/root-old/1.4.256/bin/orca-ide" ]'

# 21. Moving from the AppImage: its install is replaced, even at the same
#     version, and the AppImage ones go.
rm -rf "$ROOT" "$HOME/.local/bin"
make_appimage_install 2.5.0 && make_appimage_install 2.7.0
export ORCA_USER_DATA_PATH="$W/profile"
mkdir -p "$ORCA_USER_DATA_PATH/orcad-artifacts/x" "$ORCA_USER_DATA_PATH/.orca-remote" && : >"$ORCA_USER_DATA_PATH/kept"
run
check "replaces an AppImage install of the same version" \
  '[ "$(rc)" = 0 ] && [ "$(current)" = 2.7.0 ] && [ -x "$ROOT/2.7.0/bin/orca-ide" ] && [ ! -e "$ROOT/2.7.0/AppRun" ]'
check "removes the other AppImage versions" '[ ! -e "$ROOT/2.5.0" ]'
check "links the CLI into the server build" '[ "$(readlink -f "$BIN/orca-ide")" = "$ROOT/2.7.0/bin/orca-ide" ]'

check "removes the orcad the AppImage put in the profile, and nothing else" \
  '[ ! -e "$ORCA_USER_DATA_PATH/orcad-artifacts" ] && [ -e "$ORCA_USER_DATA_PATH/kept" ] && [ -d "$ORCA_USER_DATA_PATH/.orca-remote" ]'
mkdir -p "$ORCA_USER_DATA_PATH/orcad-artifacts"
run
check "but only when it moves off the AppImage" '[ -d "$ORCA_USER_DATA_PATH/orcad-artifacts" ]'
unset ORCA_USER_DATA_PATH

# 22. If that download fails, the AppImage install stays for the next try, and
#     it isn't something to serve from.
rm -rf "$ROOT"
make_appimage_install 2.7.0
mv "$REL/download/v2.7.0/orca-server-linux-$arch.tar.gz" "$W/held"
run
check "an AppImage install isn't a fallback" '[ "$(rc)" != 0 ] && [ -e "$ROOT/2.7.0/AppRun" ]'
mv "$W/held" "$REL/download/v2.7.0/orca-server-linux-$arch.tar.gz"

# 23. Offline, with a server that was downloaded but never switched to, as when
#     a start is interrupted: use it. Not one that's older than what ran last.
rm -rf "$ROOT"
ORCA_VERSION=2.6.0 run
rm -rf "$ROOT/current"
make_appimage_install 2.5.0
mv "$REL/latest" "$W/held"
run
check "offline: takes a server that's already downloaded" '[ "$(rc)" = 0 ] && [ "$(current)" = 2.6.0 ]'
make_appimage_install 2.7.0
run
check "offline: but not an older one" '[ "$(rc)" != 0 ] && [ "$(current)" = 2.7.0 ]'
mv "$W/held" "$REL/latest"

# 24. The volume moves to a machine of the other architecture.
rm -rf "$ROOT"
ORCA_VERSION=2.6.0 run
printf '#!/bin/sh\necho %s\n' "$([ "$arch" = x64 ] && echo aarch64 || echo x86_64)" >"$W/fakebin/uname"
PATH="$W/fakebin:$PATH" ORCA_VERSION=2.6.0 run
check "other architecture: replaces the install" '[ "$(rc)" = 0 ] && [ "$(cat "$ROOT/2.6.0/ARCH")" = "$other" ]'
PATH="$W/fakebin:$PATH" ORCA_VERSION=2.6.0 run
check "other architecture: once" '! grep -q downloading "$W/out"'
ORCA_VERSION=2.6.1 run
check "other architecture: isn't a fallback" '[ "$(rc)" != 0 ] && grep -q "no Orca runtime" "$W/out"'

# 25. A repo's NODE_OPTIONS are for its own Node, not Orca's.
rm -rf "$ROOT" "$HOME/.local/state"
NODE_OPTIONS="--require x" ORCA_VERSION=2.6.0 run
check "keeps the repo's NODE_OPTIONS out of Orca's Node" 'grep -qx -- "none --require x" "$SKILLS_LOG.node"'

echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
