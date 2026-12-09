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
render() { helm template shopops "$chart" --namespace shopops "$@"; }

laptop=$(render)
cloud=$(render -f "$chart/values-cloud.yaml")
cloud_production=$(render -f "$chart/values-cloud.yaml" --set ingress.tls.acme.environment=production)
cloud_sealed=$(render -f "$chart/values-cloud.yaml" --set alerting.slack.sealedWebhookURL=AgTest --set db.sealedPassword=AgTest)

# --- The laptop keeps its local certificate authority and gets labelled Slack messages
lacks "laptop: no Let's Encrypt" "$laptop" 'acme-staging|acme-v02'
has "laptop: the local CA issuer" "$laptop" '^  name: shopops-local-ca$'
has "laptop: Slack titles start with [laptop]" "$laptop" "title: '\[laptop\] "

# --- The cloud week
has "cloud: Let's Encrypt staging first" "$cloud" '^    server: https://acme-staging-v02\.api\.letsencrypt\.org/directory$'
has "cloud: the issuer the Ingress names" "$cloud" '^    cert-manager\.io/issuer: letsencrypt$'
has "cloud: the challenge goes through Traefik" "$cloud" '^            ingressClassName: traefik$'
has "cloud: the DuckDNS name" "$cloud" 'host: "shopops-zaid\.duckdns\.org"'
has "cloud: API image from GHCR, pinned to a commit" "$cloud" 'image: ghcr\.io/zaidmuzaffar/shopops-api:[0-9a-f]{40}$'
has "cloud: web image from GHCR, pinned to a commit" "$cloud" 'image: ghcr\.io/zaidmuzaffar/shopops-web:[0-9a-f]{40}$'
lacks "cloud: no image is pulled again on every start" "$cloud" 'imagePullPolicy: Always'
lacks "cloud: nothing sealed for the laptop's key" "$cloud" 'kind: SealedSecret'
lacks "cloud: no local CA" "$cloud" 'shopops-local-ca'
lacks "cloud: no localhost" "$cloud" 'localhost'
lacks "cloud: HTTPS on the standard port" "$cloud" 'port: "8443"'
has "cloud: Let's Encrypt production with one setting" "$cloud_production" '^    server: https://acme-v02\.api\.letsencrypt\.org/directory$'
has "cloud: Slack titles start with [cloud] once the webhook is sealed" "$cloud_sealed" "title: '\[cloud\] "
has "cloud: the sealed password becomes a SealedSecret" "$cloud_sealed" '^  name: shopops-db$'

printf 'all render tests passed\n'
