#!/usr/bin/env bash
# Unit tests for `orca-serve --pair` and the Foreman connect hook, against a
# fake runtime and a stubbed orca-install.sh. Linux only, like the script, and
# needs python3:
#
#   bash test/orca/unit/test-orca-pair.sh
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
SRC="$HERE/../../../src/orca"
W=$(mktemp -d)
trap 'pkill -9 -f -- "$W/" 2>/dev/null; rm -rf "$W"' EXIT

mkdir -p "$W/bin"
cp "$SRC/orca-serve.sh" "$W/bin/orca-serve.sh"
printf '#!/bin/sh\nexit 0\n' >"$W/bin/orca-install.sh"

export HOME="$W/home"
export ORCA_RUNTIME_ROOT="$W/root"
export ORCA_SERVE_PORT=47125
# State in HOME, as without the feature's volume (test-orca-state.sh covers it).
export ORCA_STATE_VOLUME=
export ORCA_SERVE_WAIT=10
unset TS_HOSTNAME ORCA_PAIRING_ADDRESS
SERVES="$W/serve.args"
PAIRS="$W/pair.args"
LOG="$HOME/orca-serve.log"
mkdir -p "$HOME"

# An orca-ide that serves, and makes offers for the server that's up, like the
# real one. An unused offer is the same one each time. FAKE_PAIR: "refuse" is
# an error from Orca, "garbage" isn't an answer at all.
mkdir -p "$ORCA_RUNTIME_ROOT/1.0.0/bin" "$ORCA_RUNTIME_ROOT/1.0.0/orcad"
cat >"$ORCA_RUNTIME_ROOT/1.0.0/orcad/orcad-server.js" <<'PY'
import socket, sys, time
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", int(sys.argv[1])))
s.listen()
time.sleep(120)
PY
cat >"$ORCA_RUNTIME_ROOT/1.0.0/bin/orca-ide" <<EOF
#!/bin/bash
[ -z "\${ORCA_ENVIRONMENT:-}\${ORCA_PAIRING_CODE:-}" ] || { echo '{"error": {"message": "not this server"}}'; exit 1; }
case "\$1" in
  serve)
    echo "\$*" >>"$SERVES"
    echo "\${ORCA_SERVE_PORT:-none} \${ORCA_PAIRING_ADDRESS:-none}" >"$W/serve.env"
    [ -z "\${FAKE_EXIT:-}" ] || { echo "boot failed"; exit 1; }
    exec -a "$ORCA_RUNTIME_ROOT/1.0.0/node" python3 "$ORCA_RUNTIME_ROOT/1.0.0/orcad/orcad-server.js" "\$3" ;;
  pair)
    echo "\$*" >>"$PAIRS"
    scope=runtime
    [[ "\$*" == *--mobile* ]] && scope=mobile
    case "\${FAKE_PAIR:-}" in
      refuse)
        printf '{\n  "ok": false,\n  "error": {\n    "code": "x",\n    "message": "No \\\\"pairing\\\\" here."\n  }\n}\n'
        exit 1 ;;
      unavailable)
        printf '{\n  "ok": true,\n  "result": {\n    "available": false,\n    "reason": "x",\n    "guidance": "Use a reachable hostname."\n  }\n}\n'
        exit 0 ;;
      garbage) echo "code=LEAK oops"; exit 0 ;;
    esac
    printf '{\n  "ok": true,\n  "result": {\n    "scope": "%s",\n    "pairingUrl": "orca://pair?code=OFFER_%s-1",\n    "qr": "QRSECRET"\n  }\n}\n' "\$scope" "\$scope" ;;
esac
EOF
chmod +x "$ORCA_RUNTIME_ROOT/1.0.0/bin/orca-ide"
ln -sfn 1.0.0 "$ORCA_RUNTIME_ROOT/current"

pass=0 fail=0
check() {
  if eval "$2"; then pass=$((pass + 1)); echo "ok   $1"
  else fail=$((fail + 1)); echo "FAIL $1"; sed 's/^/     | /' "$W/out" "$W/err" 2>/dev/null; fi
}
serve() { bash "$W/bin/orca-serve.sh" "$@" >"$W/out" 2>"$W/err"; echo $? >"$W/rc"; }
rc() { cat "$W/rc"; }
json() { tail -n 1 "$W/out"; }
server() { pgrep -f -- "$ORCA_RUNTIME_ROOT/1.0.0/orcad/orcad-server.js"; }
starts() { grep -c . "$SERVES" 2>/dev/null || true; }
stop_all() { pkill -9 -f -- "$ORCA_RUNTIME_ROOT/" 2>/dev/null; sleep 0.3; rm -f "$SERVES" "$PAIRS"; }

# 1. A new profile starts like any other: supervised, with no offer. An offer
#    is only made when it's asked for, so the log never holds one.
TS_HOSTNAME=env-1 serve
check "a new profile starts supervised" 'grep -q -- "--supervise" "$SERVES"'
check "and makes no offer" 'grep -q -- "--no-pairing" "$SERVES"'
check "the log is this user's alone" '[ "$(stat -c %a "$LOG")" = 600 ]'

# 2. A desktop offer, from the server that's running.
before=$(server)
serve --pair desktop
check "desktop: succeeds" '[ "$(rc)" = 0 ]'
check "desktop: stdout is one line" '[ "$(wc -l <"$W/out")" = 1 ]'
check "desktop: prints the offer as JSON" \
  'json | grep -Eq "^\{\"value\":\"orca://pair\?code=OFFER_runtime-1\",\"qr\":false,\"note\":\"[^\"]+\"\}$"'
check "desktop: the server is the same process" '[ -n "$before" ] && [ "$(server)" = "$before" ] && [ "$(starts)" = 1 ]'
check "desktop: the offer is nowhere but stdout" '! grep -q OFFER_ "$W/err" "$LOG"'

# 3. An SSH session has no TS_HOSTNAME. The offer still names the address the
#    server was started with, not this machine's own guess.
check "offers the address the server started with" 'grep -qx "pair --address env-1 --json" "$PAIRS"'
ORCA_PAIRING_ADDRESS=env-1.example serve --pair desktop
check "unless told another" 'tail -n 1 "$PAIRS" | grep -q -- "--address env-1.example "'
serve --pair desktop
check "for that offer only" 'tail -n 1 "$PAIRS" | grep -q -- "--address env-1 "'
serve --restart
check "a restart over SSH keeps the address" 'tail -n 1 "$SERVES" | grep -q -- "--pairing-address env-1 "'

TS_HOSTNAME=env-2 serve --pair desktop
check "the server's address wins over this shell's" 'tail -n 1 "$PAIRS" | grep -q -- "--address env-1 "'
ORCA_ENVIRONMENT=other ORCA_PAIRING_CODE=x serve --pair desktop
check "pairs this server, whichever one the shell's orca uses" '[ "$(rc)" = 0 ] && json | grep -q OFFER_runtime-1'

ORCA_PAIRING_ADDRESS=env-1.example serve --restart
TS_HOSTNAME=env-1 serve --restart
check "a restart keeps an address it was given before" 'tail -n 1 "$SERVES" | grep -q -- "--pairing-address env-1.example "'
check "Orca's terminals don't inherit the port or address" 'grep -qx "none none" "$W/serve.env"'

# An SSH session doesn't know the server's port either.
stop_all
ORCA_SERVE_PORT=47136 TS_HOSTNAME=env-1 serve
before=$(server)
env -u ORCA_SERVE_PORT bash "$W/bin/orca-serve.sh" --pair desktop >"$W/out" 2>"$W/err"
check "finds the server on the port it was started with" \
  'json | grep -q OFFER_runtime-1 && [ "$(server)" = "$before" ] && [ "$(starts)" = 1 ]'
env -u ORCA_SERVE_PORT bash "$W/bin/orca-serve.sh" --restart >"$W/out" 2>"$W/err"
check "a restart over SSH keeps the port" 'tail -n 1 "$SERVES" | grep -q -- "--port 47136 "'
before=$(server)
ORCA_SERVE_PORT=47137 ORCA_BOOT_WAIT=1 serve --pair desktop
check "doesn't stop a server it can't reach to pair" \
  '[ "$(rc)" != 0 ] && [ ! -s "$W/out" ] && [ "$(server)" = "$before" ] && grep -q -- "--restart" "$W/err"'
stop_all
serve

# 4. A phone's is a QR code.
serve --pair mobile
check "mobile: succeeds" '[ "$(rc)" = 0 ]'
check "mobile: asks Orca for a mobile offer" 'tail -n 1 "$PAIRS" | grep -q -- "--mobile"'
check "mobile: asks for a QR" 'json | grep -q "\"value\":\"orca://pair?code=OFFER_mobile-1\",\"qr\":true"'

# 5. Read through a pipe, the way Foreman's agent reads it, merged with stderr:
#    the last line is the result.
timeout 20 bash -c '"$0" --pair desktop 2>&1 | timeout 10 cat; echo "${PIPESTATUS[0]} ${PIPESTATUS[1]}" >"$1"' \
  "$W/bin/orca-serve.sh" "$W/pipe.rc" >"$W/out"
check "pipe: returns, and so does the reader" '[ "$(cat "$W/pipe.rc")" = "0 0" ]'
check "pipe: the last line is the offer, as JSON" \
  'tail -n 1 "$W/out" | python3 -c "import json,sys; assert json.load(sys.stdin)[\"value\"].startswith(\"orca://pair?code=\")"'

# 6. Orca refuses: fails with its reason, which is safe to show.
FAKE_PAIR=refuse serve --pair desktop
check "refused: fails, with nothing on stdout" '[ "$(rc)" != 0 ] && [ ! -s "$W/out" ]'
check "refused: says why" 'grep -q "No .*pairing.* here" "$W/err"'
FAKE_PAIR=unavailable serve --pair desktop
check "unavailable: fails, saying what to do" '[ "$(rc)" != 0 ] && [ ! -s "$W/out" ] && grep -q "Use a reachable hostname" "$W/err"'
FAKE_PAIR=garbage serve --pair desktop
check "no offer in the answer: fails" '[ "$(rc)" != 0 ] && [ ! -s "$W/out" ]'
check "no offer in the answer: doesn't repeat it" '! grep -q LEAK "$W/err"'

# 7. Unknown kinds are refused.
serve --pair laptop
check "unknown kind: exit 2" '[ "$(rc)" = 2 ] && [ "$(starts)" = 1 ]'

# 8. Nothing serving: it's started first. What it leaves running doesn't hold
#    the caller's stdout open.
stop_all
timeout 20 bash -c '"$0" --pair desktop 2>"$2" | timeout 15 cat; echo "${PIPESTATUS[0]} ${PIPESTATUS[1]}" >"$1"' \
  "$W/bin/orca-serve.sh" "$W/pipe.rc" "$W/err" >"$W/out"
check "not serving: starts it, then pairs" '[ "$(cat "$W/pipe.rc")" = "0 0" ] && [ "$(starts)" = 1 ]'
check "not serving: stdout is still only the offer" '[ "$(wc -l <"$W/out")" = 1 ] && json | grep -q OFFER_runtime-1'
stop_all
rm -rf "$HOME/.local/state/orca-feature"
ORCA_PAIRING_ADDRESS=once.example serve --pair desktop
check "not serving: nor is it kept when there's no other" \
  'grep -q -- "--address once.example " "$PAIRS" && grep -q -- "--pairing-address 127.0.0.1 " "$SERVES"'
stop_all
rm -rf "$HOME/.local/state/orca-feature"
ORCA_PAIRING_ADDRESS=once.example TS_HOSTNAME=env-1 serve --pair desktop
check "not serving: an address for the offer is only for the offer" \
  'grep -q -- "--address once.example " "$PAIRS" && grep -q -- "--pairing-address env-1 " "$SERVES"'
serve --pair desktop
check "not serving: the next offer is back to the server's" 'tail -n 1 "$PAIRS" | grep -q -- "--address env-1 "'
ORCA_PAIRING_ADDRESS=127.0.0.1 serve --restart
TS_HOSTNAME=env-1 serve --pair desktop
check "offers 127.0.0.1 if that's what the server was started with" 'tail -n 1 "$PAIRS" | grep -q -- "--address 127.0.0.1 "'
stop_all
FAKE_EXIT=1 serve --pair desktop
check "can't start: fails, saying why" '[ "$(rc)" != 0 ] && [ ! -s "$W/out" ] && grep -q "boot failed" "$W/err"'

# 9. Two at once.
stop_all
bash "$W/bin/orca-serve.sh" --pair desktop >"$W/a.out" 2>/dev/null & a=$!
bash "$W/bin/orca-serve.sh" --pair mobile >"$W/b.out" 2>/dev/null & b=$!
wait $a; ra=$?
wait $b; rb=$?
check "concurrent: both succeed, from one server" '[ "$ra$rb" = 00 ] && [ "$(starts)" = 1 ]'
check "concurrent: each gets its kind" 'grep -q "\"qr\":false" "$W/a.out" && grep -q "\"qr\":true" "$W/b.out"'
stop_all

# 10. Asked while the first start is still installing Orca: waits for it, then
#     offers the address it started with.
rm -rf "$HOME/.local/state/orca-feature"
printf '#!/bin/sh\nsleep 2\n' >"$W/bin/orca-install.sh"
TS_HOSTNAME=env-1 bash "$W/bin/orca-serve.sh" >/dev/null 2>&1 & a=$!
sleep 1
serve --pair desktop
wait $a
check "during the first start: offers that start's address" '[ "$(rc)" = 0 ] && tail -n 1 "$PAIRS" | grep -q -- "--address env-1 "'
printf '#!/bin/sh\nexit 0\n' >"$W/bin/orca-install.sh"
stop_all

# 11. The Foreman connect hook.
HOOK="$SRC/foreman-connect.sh"
mkdir -p "$W/stub"
cat >"$W/stub/orca-serve" <<EOF
#!/bin/sh
echo "orca-serve \$*" >"$W/stub.args"
if [ -n "\${STUB_FAIL:-}" ]; then
  echo "orca-install: 1.4.317 is current" >&2
  echo 'orca-serve: Orca made no pairing offer; see "/home/x/orca-serve.log"' >&2
  exit 1
fi
echo '{"value":"x"}'
EOF
chmod +x "$W/stub/orca-serve"
hook() { PATH="$W/stub:$PATH" sh "$HOOK" "$@" >"$W/out" 2>"$W/err"; echo $? >"$W/rc"; }
hook describe
check "hook describe: succeeds" '[ "$(rc)" = 0 ]'
check "hook describe: is JSON with both actions" \
  'python3 -c "import json,sys; d=json.load(open(sys.argv[1])); assert [a[\"id\"] for a in d[\"actions\"]] == [\"desktop\",\"mobile\"], d" "$W/out"'
check "hook describe: nothing to confirm, since nothing stops" '! grep -q confirm "$W/out"'
hook run mobile
check "hook run: hands off to orca-serve --pair" 'grep -qx "orca-serve --pair mobile" "$W/stub.args"'
hook run other
check "hook run: refuses unknown actions" '[ "$(rc)" = 2 ]'
STUB_FAIL=1 hook run desktop
check "hook run: a failure exits non-zero" '[ "$(rc)" = 1 ]'
check "hook run: and explains itself as JSON on its last line" \
  'tail -n 1 "$W/out" | python3 -c "import json,sys; e=json.load(sys.stdin)[\"error\"]; assert \"no pairing offer\" in e, e"'

echo
echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
