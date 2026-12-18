#!/usr/bin/env bash
# Print, for every app in apps.yaml, its Namespace and the Secret its Flux
# githubdispatch Provider reads (promo-dispatch), plus the same Secret in testkube
# (the behaviour-test reporter). The Secret holds this tier's dispatch GitHub App
# (promo-dispatch-<tier>: Contents: write on the app repos, nothing else): its ID,
# installation ID and a private key kept outside Git. notification-controller and
# the reporter mint short-lived installation tokens from it. One App per tier, so
# a tier's credentials can be revoked without the others.
# Usage: dispatch-secret.sh <tier> | kubectl apply -f -
set -euo pipefail
cd "$(dirname "$0")/.."
tier=$1
dir=${PROMO_DISPATCH_DIR:-$HOME/.config/promo}
conf=$dir/dispatch-$tier.env key=$dir/dispatch-$tier.pem
if [ ! -s "$conf" ] || [ ! -s "$key" ]; then
  echo "missing $conf or $key: tier $tier's dispatch App (promo-dispatch-$tier) IDs" >&2
  echo "(PROMO_APP_ID=..., PROMO_APP_INSTALLATION_ID=...) and its private key, chmod 600." >&2
  echo "See promo-fleet NOTES.md \"Notifications and the dispatch credentials\"." >&2
  exit 1
fi
app_id=$(sed -n 's/^PROMO_APP_ID=\([0-9][0-9]*\)$/\1/p' "$conf")
inst_id=$(sed -n 's/^PROMO_APP_INSTALLATION_ID=\([0-9][0-9]*\)$/\1/p' "$conf")
[ -n "$app_id" ] && [ -n "$inst_id" ] || { echo "$conf needs numeric PROMO_APP_ID and PROMO_APP_INSTALLATION_ID" >&2; exit 1; }
grep -q 'BEGIN .*PRIVATE KEY' "$key" || { echo "$key is not a PEM private key" >&2; exit 1; }
pem=$(cat "$key")
# Each app's namespace (its Flux Provider) and testkube (the behaviour-test reporter).
for app in $(yq '.apps[].name' apps.yaml) testkube; do
  APP=$app yq -n '.apiVersion = "v1" | .kind = "Namespace" | .metadata.name = strenv(APP)'
  echo ---
  APP=$app ID=$app_id INST=$inst_id PEM=$pem yq -n '.apiVersion = "v1" | .kind = "Secret" | .type = "Opaque" |
    .metadata = {"name": "promo-dispatch", "namespace": strenv(APP)} |
    .stringData = {"githubAppID": strenv(ID), "githubAppInstallationID": strenv(INST), "githubAppPrivateKey": strenv(PEM)}'
  echo ---
done
