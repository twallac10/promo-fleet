test_tiers_yaml_shape() {
  n=$(yq '.tiers | length' "$ROOT/tiers.yaml"); [ "$n" -ge 1 ] || fail "no tiers"
  yq -o json -I0 '.tiers[]' "$ROOT/tiers.yaml" | while read -r t; do
    echo "$t" | jq -e '(.name|type=="string") and (.clusters|type=="array" and length>0)
      and (.requiresApproval|type=="boolean") and (.onFailure=="hold" or .onFailure=="rollback")' >/dev/null \
      || fail "bad tier: $t"
  done
  [ "$(yq '.tiers[0].onFailure' "$ROOT/tiers.yaml")" = hold ] || fail "first tier must hold"
  [ "$(yq '[.tiers[] | select(.onFailure=="hold")] | length' "$ROOT/tiers.yaml")" = 1 ] || fail "only first tier holds"
}

test_apps_yaml_shape() {
  yq -o json -I0 '.apps[]' "$ROOT/apps.yaml" | while read -r a; do
    echo "$a" | jq -e '(.name|test("^[a-z][a-z0-9-]*$")) and (.repo == "promo-" + .name) and (.dependsOn|type=="array")' >/dev/null \
      || fail "bad app: $a"
  done
}

test_kind_etcd_tmpfs() {
  tiers=$(tier_names); for t in $tiers; do
    f="$ROOT/kind/$t.yaml"
    [ "$(yq .name "$f")" = "tier-$t" ] || fail "$f: name must be tier-$t"
    [ "$(yq '.tiers[] | select(.name=="'"$t"'") | .clusters[0]' "$ROOT/tiers.yaml")" = "kind-tier-$t" ] || fail "$t: cluster name"
    yq '.nodes[0].image' "$f" | grep -q '^kindest/node:v[0-9.]*@sha256:' || fail "$f: node image not pinned by digest"
    # kind node containers mount /tmp as tmpfs; etcd there avoids fsync stalls on the Docker disk.
    yq '.nodes[0].kubeadmConfigPatches[]' "$f" | yq '.etcd.local.dataDir' | grep -q '^/tmp/' || fail "$f: etcd not on tmpfs"
  done
}

test_cluster_paths() {
  tiers=$(tier_names); for t in $tiers; do
    p=$(yq 'select(.kind=="Kustomization" and .metadata.name=="flux-system") | .spec.path' "$ROOT/clusters/$t/flux-sync.yaml")
    [ "$p" = "./clusters/$t" ] || fail "$t: sync path is '$p'"
    u=$(yq 'select(.kind=="GitRepository") | .spec.url' "$ROOT/clusters/$t/flux-sync.yaml")
    [ "$u" = "https://github.com/twallac10/promo-fleet" ] || fail "$t: url $u"
  done
}

test_customize_renames_app() {
  tmp=$(mktemp -d); cp -R "$TEMPLATE_DIR"/. "$tmp/"; rm -rf "$tmp/.git"
  "$ROOT/scripts/customize-app.sh" "$tmp" kyverno
  ! grep -rqw example "$tmp/base" "$tmp/tiers" "$tmp/chart" "$tmp/mirror" || fail "example left: $(grep -rlw example "$tmp/base" "$tmp/tiers" "$tmp/chart" "$tmp/mirror")"
  [ "$(yq .name "$tmp/chart/Chart.yaml")" = promo-kyverno ] || fail "chart name"
  [ "$(yq .wrapper.name "$tmp/mirror/chart.yaml")" = promo-kyverno ] || fail "wrapper name"
  [ "$(yq .spec.url "$tmp/base/ocirepository.yaml")" = oci://ghcr.io/twallac10/charts/promo-kyverno ] || fail "oci url"
  (cd "$tmp" && ROOT="$tmp" tests/run.sh >/dev/null) || fail "customized repo tests fail"
}

test_up_down_idempotent() {
  [ "${LIVE:-0}" = 1 ] || { echo "skip (LIVE=1 to run)"; return 0; }
  cd "$ROOT"
  task up -- dev && task up -- dev || fail "up not idempotent"
  task down -- dev && task down -- dev || fail "down not idempotent"
}

test_repos_sync_copies_template_owned_only() {
  tmp=$(mktemp -d); d="$tmp/promo-kyverno"
  mkdir "$d"; cp -R "$TEMPLATE_DIR"/. "$d/"; rm -rf "$d/.git"
  "$ROOT/scripts/customize-app.sh" "$d" kyverno
  echo "# sentinel-values" >> "$d/chart/values.yaml"
  echo "# sentinel-tier" >> "$d/tiers/dev/tier.yaml"
  echo "stale" > "$d/tests/lib/lib.sh"
  "$ROOT/scripts/repos-sync.sh" "$d"
  grep -q sentinel-values "$d/chart/values.yaml" || fail "app-owned chart/values.yaml overwritten"
  grep -q sentinel-tier "$d/tiers/dev/tier.yaml" || fail "app-owned tier.yaml overwritten"
  diff -q "$TEMPLATE_DIR/tests/lib/lib.sh" "$d/tests/lib/lib.sh" >/dev/null || fail "tests/lib/lib.sh not synced"
  ! grep -rlw example "$d/.github" "$d/scripts" "$d/tests" "$d/tiers" || fail "example left after sync"
  (cd "$d" && ROOT="$d" tests/run.sh >/dev/null) || fail "synced repo tests fail"
}

test_dispatch_secret_manifests() {
  dir=$(mktemp -d)
  # One dispatch App per tier: dev's files must not serve stg.
  printf 'PROMO_APP_ID=123\nPROMO_APP_INSTALLATION_ID=456\n' > "$dir/dispatch-dev.env"
  printf -- '-----BEGIN RSA PRIVATE KEY-----\nabc\n-----END RSA PRIVATE KEY-----\n' > "$dir/dispatch-dev.pem"
  printf 'PROMO_APP_ID=789\nPROMO_APP_INSTALLATION_ID=1011\n' > "$dir/dispatch-stg.env"
  out=$(PROMO_DISPATCH_DIR="$dir" "$ROOT/scripts/dispatch-secret.sh" dev)
  for a in $(yq '.apps[].name' "$ROOT/apps.yaml") testkube; do
    [ "$a" = testkube ] || echo "$out" | yq -e "select(.kind==\"Namespace\" and .metadata.name==\"$a\")" >/dev/null || fail "no Namespace $a"
    s=$(echo "$out" | yq -o json -I0 "select(.kind==\"Secret\" and .metadata.namespace==\"$a\" and .metadata.name==\"promo-dispatch\") | .stringData")
    # Flux needs exactly one of githubAppID/ClientID and one of InstallationID/Owner; no PAT left behind.
    echo "$s" | jq -e '.githubAppID == "123" and .githubAppInstallationID == "456"
      and (.githubAppPrivateKey | startswith("-----BEGIN RSA PRIVATE KEY-----"))
      and (keys == ["githubAppID", "githubAppInstallationID", "githubAppPrivateKey"])' >/dev/null \
      || fail "Secret promo-dispatch in $a: $s"
  done
  [ "$(echo "$out" | yq 'select(.kind=="Secret") | .metadata.name' | grep -vc -- '---')" = "$(( $(yq '.apps | length' "$ROOT/apps.yaml") + 1 ))" ] || fail "want one Secret per app plus testkube"
  if err=$(PROMO_DISPATCH_DIR="$dir" "$ROOT/scripts/dispatch-secret.sh" stg 2>&1 >/dev/null); then fail "stg without its own key must fail"; fi
  echo "$err" | grep -q "$dir/dispatch-stg.pem" || fail "error must name the tier's key path: $err"
  echo "$err" | grep -q "promo-dispatch-stg" || fail "error must name the tier's App: $err"
  printf 'PROMO_APP_ID=abc\n' > "$dir/dispatch-dev.env"
  if PROMO_DISPATCH_DIR="$dir" "$ROOT/scripts/dispatch-secret.sh" dev >/dev/null 2>&1; then fail "non-numeric or missing IDs must fail"; fi
}

test_retest_manifest() {
  # task retest -- <tier> <app>: a fresh behaviour run for the app's current release.
  out=$("$ROOT/scripts/retest.sh" --dry-run dev prometheus) || fail "dry run failed: $out"
  echo "$out" | yq -e '.kind == "TestWorkflowExecution" and .metadata.namespace == "testkube"
    and .spec.testWorkflow.name == "prometheus-behaviour"' >/dev/null || fail "manifest: $out"
  echo "$out" | yq '.metadata.name' | grep -Eq '^prometheus-behaviour-retest-[0-9]{10}$' || fail "name: $(echo "$out" | yq .metadata.name)"
  if "$ROOT/scripts/retest.sh" --dry-run dev nosuchapp >/dev/null 2>&1; then fail "unknown app accepted"; fi
  if "$ROOT/scripts/retest.sh" --dry-run qa prometheus >/dev/null 2>&1; then fail "unknown tier accepted"; fi
}
