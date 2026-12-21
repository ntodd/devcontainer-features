#!/usr/bin/env bash
# Unit tests for scripts/report-release-failure.sh, against a stubbed gh.
#
#   bash scripts/test-report-release-failure.sh
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
SUT="$HERE/report-release-failure.sh"
W=$(mktemp -d)
trap 'rm -rf "$W"' EXIT

# A gh with one issue at most, kept in files: its number, and its text.
mkdir -p "$W/bin"
cat >"$W/bin/gh" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$W/calls"
body() { while [ $# -gt 0 ]; do [ "$1" = --body ] && printf '%s\n' "$2"; shift; done; }
case "$1 $2" in
  "run view") [ -z "${GH_JOBS_FAIL:-}" ] || exit 1; cat "$W/jobs" ;;
  "label create") ;;
  "issue list") [ -z "${GH_LIST_FAILS:-}" ] || exit 1; cat "$W/number" 2>/dev/null || true ;;
  "issue view") cat "$W/issue" ;;
  "issue create") echo 41 >"$W/number"; body "$@" >"$W/issue" ;;
  "issue comment") body "$@" >>"$W/issue" ;;
  *) echo "unexpected: $*" >&2; exit 9 ;;
esac
EOF
chmod +x "$W/bin/gh"
export W PATH="$W/bin:$PATH" GITHUB_REPOSITORY=o/r GITHUB_RUN_ID=77 GITHUB_SERVER_URL=https://github.com

pass=0 fail=0
check() {
  if eval "$2"; then pass=$((pass + 1)); echo "ok   $1"
  else fail=$((fail + 1)); echo "FAIL $1"; sed 's/^/     | /' "$W/out" "$W/calls" 2>/dev/null; fi
}
calls() { grep -c "^$1" "$W/calls"; }
report() { GITHUB_SHA=$2 bash "$SUT" "$1" >"$W/out" 2>&1; echo $? >"$W/rc"; }
: >"$W/calls"
printf 'test-compose\nunit\n' >"$W/jobs"

# 1. Nothing open: file one, with what's needed to look into it.
report 1.4.307 aaa
check "files an issue" '[ "$(cat "$W/rc")" = 0 ] && [ "$(calls "issue create")" = 1 ]'
check "names the Orca version in the title" 'grep "^issue create" "$W/calls" | grep -q "Orca 1.4.307"'
check "lists the jobs that failed" 'grep -q -- "- test-compose" "$W/issue" && grep -q -- "- unit" "$W/issue"'
check "links the run" 'grep -q "https://github.com/o/r/actions/runs/77" "$W/issue"'

# 2. The next day, the same release on the same commit: already said.
report 1.4.307 aaa
check "says nothing twice" '[ "$(calls "issue create")" = 1 ] && [ "$(calls "issue comment")" = 0 ]'

# 3. A newer release fails too, or the same one on another commit: a comment.
report 1.4.309 aaa
check "comments on the open issue for another release" '[ "$(calls "issue create")" = 1 ] && [ "$(calls "issue comment")" = 1 ]'
report 1.4.309 bbb
check "and for another commit" '[ "$(calls "issue comment")" = 2 ]'

# 4. A version that's a prefix of one already reported is a different one.
report 1.4.30 aaa
check "doesn't take 1.4.30 for 1.4.307" '[ "$(calls "issue comment")" = 3 ]'

# 5. If the open issues can't be read, fail rather than file another.
GH_LIST_FAILS=1 report 1.4.310 aaa
check "fails if it can't look for an open issue" '[ "$(cat "$W/rc")" != 0 ] && [ "$(calls "issue create")" = 1 ]'

# 6. The names of the failed jobs are extra: file the issue without them.
rm "$W/number"
GH_JOBS_FAIL=1 report 1.4.311 aaa
check "files an issue even if it can't list the failed jobs" \
  '[ "$(cat "$W/rc")" = 0 ] && [ "$(calls "issue create")" = 2 ] && grep -q "none listed" "$W/issue"'

echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
