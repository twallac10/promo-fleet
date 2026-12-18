# testkube/report/report.sh: the last step of every behaviour TestWorkflow (template promo-report).
report_env() { # <junit dir> -> runs report.sh with stubs (JWT in <junit dir>/gh-app.jwt unless NO_JWT=1); prints stdout
  [ "${NO_JWT:-0}" = 1 ] || printf 'jwt-abc' > "$1/gh-app.jwt"
  PATH="$ROOT/tests/fixtures/bin:$PATH" APP=kyverno TIER=dev EXECUTION=exec-1 JUNIT_DIR="$1" \
    GH_APP_INSTALLATION_ID=456 GH_APP_JWT_FILE="$1/gh-app.jwt" CURL_LOG="$CURL_LOG" sh "$ROOT/testkube/report/report.sh"
}
case_file() { printf '<testcase name="%s" time="1"%s\n' "$2" "$([ "$3" = pass ] && echo '/>' || echo '><failure message="boom"/></testcase>')" > "$1/$2.xml"; }

test_report_builds_junit() {
  d=$(mktemp -d); CURL_LOG=$(mktemp); case_file "$d" a pass; case_file "$d" b pass
  EXPECTED="a b" report_env "$d" >/dev/null || fail "report failed"
  x="$d/junit.xml"; yq -p xml -o json '.' "$x" >/dev/null || fail "not XML: $(cat "$x")"
  [ "$(yq -p xml '.testsuites.testsuite."+@name"' "$x")" = kyverno ] || fail "suite name"
  [ "$(yq -p xml '.testsuites.testsuite."+@tests"' "$x")" = 2 ] || fail "tests count: $(cat "$x")"
  [ "$(yq -p xml '.testsuites.testsuite."+@failures"' "$x")" = 0 ] || fail "failures count"
}

test_report_marks_missing_checks_as_errors() {
  d=$(mktemp -d); CURL_LOG=$(mktemp); case_file "$d" a pass; case_file "$d" b fail
  EXPECTED="a b c" report_env "$d" >/dev/null || fail "report failed"
  x="$d/junit.xml"
  [ "$(yq -p xml '.testsuites.testsuite."+@tests"' "$x")" = 3 ] || fail "tests count"
  [ "$(yq -p xml '.testsuites.testsuite."+@failures"' "$x")" = 1 ] || fail "failures count"
  [ "$(yq -p xml '.testsuites.testsuite."+@errors"' "$x")" = 1 ] || fail "errors count: $(cat "$x")"
  grep -q 'name="c"' "$x" || fail "missing check not named"
}

test_report_payload() {
  d=$(mktemp -d); CURL_LOG=$(mktemp); case_file "$d" a pass
  EXPECTED=a report_env "$d" >/dev/null || fail "report failed"
  grep -qx 'https://api.github.com/repos/twallac10/promo-kyverno/dispatches' "$CURL_LOG.args" || fail "url: $(cat "$CURL_LOG.args")"
  grep -qx 'Authorization: Bearer ghs_stub' "$CURL_LOG.args" || fail "dispatch must use the installation token: $(cat "$CURL_LOG.args")"
  b=$(cat "$CURL_LOG.body")
  echo "$b" | jq -e '.event_type == "TestReport/kyverno.kyverno"
    and .client_payload.app == "kyverno" and .client_payload.tier == "dev" and .client_payload.execution == "exec-1"
    and .client_payload.release_id == "sha256:1111111111111111111111111111111111111111111111111111111111111111"
    and .client_payload.digest == "sha256:2222222222222222222222222222222222222222222222222222222222222222"
    and .client_payload.revision == "3"' >/dev/null || fail "payload: $b"
  [ "$(echo "$b" | jq -r .client_payload.junit_b64 | base64 -d)" = "$(cat "$d/junit.xml")" ] || fail "junit_b64 doesn't decode to junit.xml"
}

test_report_fails_loudly_when_dispatch_fails() {
  d=$(mktemp -d); CURL_LOG=$(mktemp); case_file "$d" a pass
  if err=$(EXPECTED=a CURL_FAIL=1 report_env "$d" 2>&1); then fail "dispatch failure must fail the step"; fi
  echo "$err" | grep -q 'promo-kyverno' || fail "error must name the repo: $err"
}

test_report_template_wiring() {
  t="$ROOT/testkube/report/promo-report.yaml"; [ -f "$t" ] || fail "missing $t"
  [ "$(yq 'select(.kind=="TestWorkflowTemplate") | .metadata.name' "$t")" = promo-report ] || fail "template name"
  [ "$(yq 'select(.kind=="TestWorkflowTemplate") | [.spec.steps[].name] | join(",")' "$t")" = "sign app jwt,report results" ] || fail "steps: sign, then report"
  [ "$(yq 'select(.kind=="TestWorkflowTemplate") | [.spec.steps[] | select(.condition != "always")] | length' "$t")" = 0 ] || fail "both steps must run always"
  # The key reaches only the signing step; the reporter gets the installation ID, never the key.
  [ "$(yq 'select(.kind=="TestWorkflowTemplate") | [.spec.steps[].container.env[] | select(.valueFrom.secretKeyRef.key == "githubAppPrivateKey")] | length' "$t")" = 1 ] || fail "private key must reach one step only"
  [ "$(yq 'select(.kind=="TestWorkflowTemplate") | .spec.steps[0].container.env[] | select(.valueFrom.secretKeyRef.key == "githubAppPrivateKey") | .name' "$t")" = GH_APP_PRIVATE_KEY ] || fail "key only in the sign step"
  ! grep -q 'key: token' "$t" || fail "PAT key still referenced"
  # Each app chart brings its own test ServiceAccount, scoped to its own HelmRelease.
  [ -z "$(yq 'select(.kind == "ServiceAccount" or .kind == "ClusterRole" or .kind == "ClusterRoleBinding") | .kind' "$t" | grep -v -- '---')" ] || fail "no shared SA or cluster-wide RBAC in promo-report.yaml"
  yq -o json -I0 '.configMapGenerator[] | select(.name=="promo-report")' "$ROOT/testkube/report/kustomization.yaml" | grep -q report.sh || fail "report.sh ConfigMap"
  yq -o json -I0 '.configMapGenerator[] | select(.name=="promo-report")' "$ROOT/testkube/report/kustomization.yaml" | grep -q app-jwt.sh || fail "app-jwt.sh ConfigMap"
}

test_report_during_upgrade() {
  # The check runs as a post-upgrade hook, before helm-controller records the new
  # release in status.history: history[0] is still the previous chart.
  d=$(mktemp -d); CURL_LOG=$(mktemp); case_file "$d" a pass
  STUB_HISTORY_CHART=3.9.2-4+e496e919787a STUB_REVISION=4 EXPECTED=a report_env "$d" >/dev/null || fail "report failed"
  b=$(cat "$CURL_LOG.body")
  echo "$b" | jq -e '.client_payload.digest == "sha256:2222222222222222222222222222222222222222222222222222222222222222"
    and .client_payload.revision == "5"' >/dev/null || fail "must report the release being installed (digest from the OCIRepository, revision 5): $b"
}

test_report_refuses_mismatched_chart() {
  # The OCIRepository and the chart helm-controller is installing must agree.
  d=$(mktemp -d); CURL_LOG=$(mktemp); case_file "$d" a pass
  if err=$(STUB_ATTEMPTED=3.9.2-5+deadbeef0000 EXPECTED=a report_env "$d" 2>&1); then fail "mismatched chart reported"; fi
  echo "$err" | grep -q 'deadbeef0000' || fail "error must show the chart: $err"
  [ ! -s "$CURL_LOG.body" ] || fail "nothing may be sent"
  [ ! -e "$d/gh-app.jwt" ] || fail "JWT left on the shared volume after an early exit"
}

test_report_app_token_exchange() {
  # The JWT buys a token for this app's repo only, Contents: write; then it is deleted.
  d=$(mktemp -d); CURL_LOG=$(mktemp); case_file "$d" a pass
  EXPECTED=a report_env "$d" >/dev/null || fail "report failed"
  grep -qx 'https://api.github.com/app/installations/456/access_tokens' "$CURL_LOG.token.args" || fail "token url: $(cat "$CURL_LOG.token.args")"
  grep -qx 'Authorization: Bearer jwt-abc' "$CURL_LOG.token.args" || fail "token exchange must use the JWT"
  jq -e '.repositories == ["promo-kyverno"] and .permissions == {"contents": "write"}' "$CURL_LOG.token.body" >/dev/null \
    || fail "token scope: $(cat "$CURL_LOG.token.body")"
  [ ! -e "$d/gh-app.jwt" ] || fail "JWT left on the shared volume"
}

test_report_fails_without_app_token() {
  d=$(mktemp -d); CURL_LOG=$(mktemp); case_file "$d" a pass
  if err=$(EXPECTED=a CURL_TOKEN_FAIL=1 report_env "$d" 2>&1); then fail "token failure must fail the step"; fi
  echo "$err" | grep -q 'installation token' || fail "error must say why: $err"
  [ ! -e "$CURL_LOG.body" ] || fail "dispatched without a token"
  [ ! -e "$d/gh-app.jwt" ] || fail "JWT left on the shared volume"
  if err=$(EXPECTED=a NO_JWT=1 report_env "$d" 2>&1); then fail "missing JWT must fail the step"; fi
  echo "$err" | grep -q 'no App JWT' || fail "error must name the JWT: $err"
}

test_app_jwt_signs_rs256() {
  d=$(mktemp -d)
  openssl genrsa -out "$d/key.pem" 2048 2>/dev/null; openssl rsa -in "$d/key.pem" -pubout -out "$d/pub.pem" 2>/dev/null
  GH_APP_ID=123 GH_APP_PRIVATE_KEY=$(cat "$d/key.pem") GH_APP_JWT_FILE="$d/jwt" sh "$ROOT/testkube/report/app-jwt.sh" >/dev/null || fail "app-jwt failed"
  IFS=. read -r h c s < "$d/jwt" || [ -n "$s" ] # no trailing newline
  unb64() { local x=$1; while [ $(( ${#x} % 4 )) -ne 0 ]; do x="$x="; done; printf '%s' "$x" | tr -- '-_' '+/' | openssl base64 -d -A; }
  unb64 "$h" | jq -e '. == {"alg": "RS256", "typ": "JWT"}' >/dev/null || fail "header: $(unb64 "$h")"
  now=$(date +%s)
  unb64 "$c" | jq -e --argjson now "$now" '.iss == "123" and .iat <= $now and (.exp - .iat) <= 600 and .exp > $now' >/dev/null || fail "claims: $(unb64 "$c")"
  unb64 "$s" > "$d/sig"
  printf '%s.%s' "$h" "$c" | openssl dgst -sha256 -verify "$d/pub.pem" -signature "$d/sig" >/dev/null || fail "signature does not verify"
}
