#!/bin/sh
# First step of promo-report: sign a GitHub App JWT (RS256, 9 minutes) for the
# tier's dispatch App (promo-dispatch-<tier>), so report.sh can exchange it for a
# short-lived installation token.
# The private key stays in this container (/tmp); only the JWT goes to the shared
# /data volume, and report.sh deletes it once used.
# POSIX sh: runs in alpine/openssl (no curl, no jq).
# Env: GH_APP_ID, GH_APP_PRIVATE_KEY (PEM), GH_APP_JWT_FILE (/data/gh-app.jwt)
set -eu
out=${GH_APP_JWT_FILE:-/data/gh-app.jwt}
key=$(mktemp)
trap 'rm -f "$key"' EXIT
printf '%s\n' "$GH_APP_PRIVATE_KEY" > "$key"
chmod 600 "$key"

b64url() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }
now=$(date +%s)
# iat 60s in the past for clock drift; GitHub allows at most 10 minutes.
header=$(printf '{"alg":"RS256","typ":"JWT"}' | b64url)
claims=$(printf '{"iat":%s,"exp":%s,"iss":"%s"}' $((now - 60)) $((now + 540)) "$GH_APP_ID" | b64url)
sig=$(printf '%s.%s' "$header" "$claims" | openssl dgst -sha256 -sign "$key" -binary | b64url)
umask 077
printf '%s.%s.%s' "$header" "$claims" "$sig" > "$out"
echo "app-jwt: signed a JWT for App $GH_APP_ID"
