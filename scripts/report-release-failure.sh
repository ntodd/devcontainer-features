#!/usr/bin/env bash
# Files an issue when the orca feature fails its tests with an Orca release, or
# comments on the one that's already open, whichever release that's for: until
# it's fixed, the next one usually fails the same way. Run by .github/workflows/test.yaml,
# with gh signed in and GitHub's own GITHUB_* variables set.
#
#   scripts/report-release-failure.sh <orca version>
set -euo pipefail

version=${1:?usage: report-release-failure.sh <orca version>}
label=orca-release
repo=$GITHUB_REPOSITORY
run="$GITHUB_SERVER_URL/$repo/actions/runs/$GITHUB_RUN_ID"
# Said once per release and commit, so a daily run doesn't repeat itself.
marker="<!-- orca $version at $GITHUB_SHA -->"

failed=$(gh run view "$GITHUB_RUN_ID" -R "$repo" --json jobs \
  --jq '.jobs[] | select(.conclusion == "failure") | .name' | sed 's/^/- /') || failed=
body="The feature's tests fail with Orca $version, on $GITHUB_SHA.

Failed jobs:

${failed:-- (none listed, see the run)}

$run
$marker"

number=$(gh issue list -R "$repo" --state open --label "$label" --limit 1 --json number --jq '.[0].number // empty')
if [ -z "$number" ]; then
  gh label create "$label" -R "$repo" --force --color D93F0B \
    --description "The orca feature fails with a new Orca release"
  gh issue create -R "$repo" --title "The orca feature fails with Orca $version" --label "$label" --body "$body"
  exit 0
fi
said=$(gh issue view "$number" -R "$repo" --json body,comments --jq '.body, .comments[].body')
if grep -qF -- "$marker" <<<"$said"; then
  echo "issue $number already covers Orca $version at $GITHUB_SHA"
else
  gh issue comment "$number" -R "$repo" --body "$body"
fi
