#!/bin/sh
# Last step of every behaviour TestWorkflow (template promo-report), run even
# when tests failed: build one junit.xml from the checks' <testcase> files, read
# which release was tested from the app's HelmRelease, and send it all to the
# app repo as a repository_dispatch (TestReport/<app>.<app>). There the promote
# workflow checks it against main, stores it in GHCR and signs it.
# POSIX sh: runs in alpine/kubectl (no bash, no jq).
# Auth: the tier's dispatch GitHub App (promo-dispatch-<tier>). app-jwt.sh (the
# step before) signs a JWT; this exchanges it for an installation token scoped to
# this app's repo, Contents: write.
# Env: APP, TIER, EXPECTED (check names), EXECUTION, GH_APP_INSTALLATION_ID,
#      GH_APP_JWT_FILE (/data/gh-app.jwt), JUNIT_DIR (/data/junit)
set -eu
dir=${JUNIT_DIR:-/data/junit}
jwt_file=${GH_APP_JWT_FILE:-/data/gh-app.jwt}
# The JWT can mint tokens for the whole installation: gone from /data on every exit path.
trap 'rm -f "$jwt_file"' EXIT
repo=twallac10/promo-$APP

# One <testcase> per expected check; a check that never wrote one is an error.
tests=0 failures=0 errors=0 cases=
for c in $EXPECTED; do
  tests=$((tests + 1))
  if [ -s "$dir/$c.xml" ]; then
    case=$(cat "$dir/$c.xml")
    if grep -q '<failure' "$dir/$c.xml"; then failures=$((failures + 1)); fi
  else
    case="<testcase name=\"$c\"><error message=\"check did not report (aborted or timed out)\"/></testcase>"
    errors=$((errors + 1))
  fi
  cases="$cases$case
"
done
printf '<?xml version="1.0" encoding="UTF-8"?>\n<testsuites>\n<testsuite name="%s" tests="%s" failures="%s" errors="%s">\n%s</testsuite>\n</testsuites>\n' \
  "$APP" "$tests" "$failures" "$errors" "$cases" > "$dir/junit.xml"
echo "junit: $tests tests, $failures failures, $errors errors"

# The release these tests ran against. The run is a post-upgrade hook, so
# helm-controller hasn't recorded the new release in status.history yet: use the
# attempt helm-controller is making (lastAttemptedRevision*, set when it starts).
hr="kubectl get helmrelease $APP -n $APP -o"
release_id=$($hr "jsonpath={.metadata.annotations.event\.toolkit\.fluxcd\.io/release-id}")
digest=$($hr "jsonpath={.status.lastAttemptedRevisionDigest}")
attempted=$($hr "jsonpath={.status.lastAttemptedRevision}")
case $digest in "sha256:${attempted##*+}"*) ;; *)
  echo "report: chart being installed ($attempted) doesn't match its digest $digest; not reporting" >&2
  exit 1;;
esac
revision=$($hr "jsonpath={.status.history[0].version}")
# Mid-upgrade, history[0] is the previous release: this run is for the next revision.
[ "$($hr "jsonpath={.status.history[0].chartVersion}")" = "$attempted" ] || revision=$((revision + 1))

# Installation token: one repo, Contents: write (the minimum for repository_dispatch), 1 hour.
if [ ! -s "$jwt_file" ]; then
  echo "report: no App JWT at $jwt_file (did the sign step fail?); not reporting" >&2
  exit 1
fi
if ! resp=$(curl -fsS --retry 3 -X POST "https://api.github.com/app/installations/$GH_APP_INSTALLATION_ID/access_tokens" \
    -H "Authorization: Bearer $(cat "$jwt_file")" -H "Accept: application/vnd.github+json" \
    --data-binary "{\"repositories\":[\"promo-$APP\"],\"permissions\":{\"contents\":\"write\"}}"); then
  echo "report: could not get an installation token for $repo from the tier's dispatch App; not reporting" >&2
  exit 1
fi
rm -f "$jwt_file" # used: don't keep it for the dispatch
token=$(printf '%s' "$resp" | tr -d '\n' | grep -o '"token"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 | sed 's/.*"\([^"]*\)"$/\1/')
[ -n "$token" ] || { echo "report: no token in the installation token response; not reporting" >&2; exit 1; }

body=$(mktemp)
printf '{"event_type":"TestReport/%s.%s","client_payload":{"app":"%s","tier":"%s","release_id":"%s","digest":"%s","revision":"%s","execution":"%s","junit_b64":"%s"}}' \
  "$APP" "$APP" "$APP" "$TIER" "$release_id" "$digest" "$revision" "$EXECUTION" "$(base64 < "$dir/junit.xml" | tr -d '\n')" > "$body"
if ! curl -fsS --retry 3 -X POST "https://api.github.com/repos/$repo/dispatches" \
    -H "Authorization: Bearer $token" -H "Accept: application/vnd.github+json" \
    --data-binary "@$body"; then
  echo "report: could not send the test report to $repo; no evidence for this run (task retest -- $TIER $APP)" >&2
  exit 1
fi
echo "report: sent TestReport for $APP $TIER release $release_id"
