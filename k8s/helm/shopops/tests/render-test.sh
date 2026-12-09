#!/usr/bin/env bash
# Render tests for the ShopOps chart: what the laptop and the cloud week get from the same
# chart (docs/cloud-week.md). Needs helm. Run from the repository root:
#   bash k8s/helm/shopops/tests/render-test.sh
set -euo pipefail

chart=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

fail() { printf 'FAIL %s\n' "$*" >&2; exit 1; }
pass() { printf 'ok   %s\n' "$*"; }
has() { # description rendered-text extended-regex
  grep -qE -- "$3" <<< "$2" || fail "$1: no line matches [$3]"
  pass "$1"
}
lacks() { # description rendered-text extended-regex
  if grep -qE -- "$3" <<< "$2"; then
    fail "$1: [$3] must not appear"
  fi
  pass "$1"
}
lacks_text() { # description rendered-text exact-text
  if grep -qF -- "$3" <<< "$2"; then
    fail "$1"
  fi
  pass "$1"
}
render() { helm template shopops "$chart" --namespace shopops "$@"; }

# values-cloud.yaml changes during the week (sealed values, the production certificate), so
# the checks below hold before and after launch day; settings under test are set explicitly.
laptop=$(render)
cloud=$(render -f "$chart/values-cloud.yaml")
cloud_staging=$(render -f "$chart/values-cloud.yaml" --set ingress.tls.acme.environment=staging)
cloud_production=$(render -f "$chart/values-cloud.yaml" --set ingress.tls.acme.environment=production)
cloud_sealed=$(render -f "$chart/values-cloud.yaml" --set alerting.slack.sealedWebhookURL=AgTest --set db.sealedPassword=AgTest)

# The laptop's sealed values: only the laptop's key opens them, so they must never reach the cloud.
laptop_db=$(sed -n 's/^  sealedPassword: "\(.*\)"$/\1/p' "$chart/values.yaml")
laptop_slack=$(sed -n 's/^    sealedWebhookURL: "\(.*\)"$/\1/p' "$chart/values.yaml")
[[ -n $laptop_db && -n $laptop_slack ]] || fail "the laptop's sealed values were not found in values.yaml"

# --- The laptop keeps its local certificate authority and gets labelled Slack messages
lacks "laptop: no Let's Encrypt" "$laptop" 'acme-staging|acme-v02'
has "laptop: the local CA issuer" "$laptop" '^  name: shopops-local-ca$'
has "laptop: Slack titles start with [laptop]" "$laptop" "title: '\[laptop\] "

# --- The cloud week
has "cloud: Let's Encrypt" "$cloud" '^    server: https://acme-(staging-)?v02\.api\.letsencrypt\.org/directory$'
has "cloud: the issuer the Ingress names" "$cloud" '^    cert-manager\.io/issuer: letsencrypt$'
has "cloud: the challenge goes through Traefik" "$cloud" '^            ingressClassName: traefik$'
has "cloud: the DuckDNS name" "$cloud" 'host: "shopops-zaid\.duckdns\.org"'
has "cloud: API image from GHCR, pinned to a commit" "$cloud" 'image: ghcr\.io/zaidmuzaffar/shopops-api:[0-9a-f]{40}$'
has "cloud: web image from GHCR, pinned to a commit" "$cloud" 'image: ghcr\.io/zaidmuzaffar/shopops-web:[0-9a-f]{40}$'
lacks "cloud: no image is pulled again on every start" "$cloud" 'imagePullPolicy: Always'
lacks_text "cloud: not the laptop's sealed database password" "$cloud" "$laptop_db"
lacks_text "cloud: not the laptop's sealed Slack webhook" "$cloud" "$laptop_slack"
lacks "cloud: no local CA" "$cloud" 'shopops-local-ca'
lacks "cloud: no localhost" "$cloud" 'localhost'
lacks "cloud: HTTPS on the standard port" "$cloud" 'port: "8443"'
has "cloud: Let's Encrypt staging" "$cloud_staging" '^    server: https://acme-staging-v02\.api\.letsencrypt\.org/directory$'
has "cloud: Let's Encrypt production with one setting" "$cloud_production" '^    server: https://acme-v02\.api\.letsencrypt\.org/directory$'
has "cloud: Slack titles start with [cloud] once the webhook is sealed" "$cloud_sealed" "title: '\[cloud\] "
has "cloud: the sealed password becomes a SealedSecret" "$cloud_sealed" '^  name: shopops-db$'

printf 'all render tests passed\n'
