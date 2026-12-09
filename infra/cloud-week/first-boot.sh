#!/usr/bin/env bash
# ShopOps cloud week: the first boot of the k3s instance (docs/cloud-week.md).
#
# The instance's user data (infra/cloud-week/user-data.yaml.tftpl) writes the settings to
# /etc/shopops/cloud-week.env, downloads this file from GitHub, checks it against the
# SHA-256 that Terraform computed from the same file, installs it as
# /usr/local/sbin/shopops-first-boot and runs it once, as root, on the first boot. It
# installs k3s and the add-ons at the versions the laptop runs and hands the app to Argo CD,
# which deploys it from Git. The log is /var/log/shopops-first-boot.log.
#
# The same file also holds three small jobs that systemd runs later:
#   shopops-first-boot duckdns-update   point the DuckDNS name at this instance (every boot)
#   shopops-first-boot backup-sync      copy new database dumps to S3 (every hour)
#   shopops-first-boot fetch-backups    copy them back after the server was rebuilt
#
# The DuckDNS token and the Sealed Secrets key pass through here. Never add "set -x".
set -euo pipefail
shopt -s inherit_errexit

# Settings, read from /etc/shopops/cloud-week.env by load_env.
HOSTNAME_FQDN=${HOSTNAME_FQDN:-}
WEEK_ENDS_AT=${WEEK_ENDS_AT:-}
AWS_REGION=${AWS_REGION:-}
BACKUP_BUCKET=${BACKUP_BUCKET:-}
PARAM_SEALING_CRT=${PARAM_SEALING_CRT:-}
PARAM_SEALING_KEY=${PARAM_SEALING_KEY:-}
PARAM_DUCKDNS_TOKEN=${PARAM_DUCKDNS_TOKEN:-}
REPO_URL=${REPO_URL:-}
K3S_VERSION=${K3S_VERSION:-}
HELM_VERSION=${HELM_VERSION:-}
SEALED_SECRETS_CHART_VERSION=${SEALED_SECRETS_CHART_VERSION:-}
CERT_MANAGER_VERSION=${CERT_MANAGER_VERSION:-}
KPS_CHART_VERSION=${KPS_CHART_VERSION:-}
ARGOCD_VERSION=${ARGOCD_VERSION:-}

ENV_FILE=/etc/shopops/cloud-week.env
SCRIPT_PATH=/usr/local/sbin/shopops-first-boot
LOG=/var/log/shopops-first-boot.log
STATE_DIR=/var/lib/shopops
REPO_DIR=/opt/shopops
K3S_STORAGE=/var/lib/rancher/k3s/storage
SEALING_LABEL=sealedsecrets.bitnami.com/sealed-secrets-key
export KUBECONFIG=/etc/rancher/k3s/k3s.yaml

# ---------------------------------------------------------------- small helpers

step() { printf '\n== %s UTC  %s\n' "$(date -u +%H:%M:%S)" "$*"; }

# 2026-12-18T18:00:00+05:00 -> "2026-12-18 13:00:00 UTC", the form OnCalendar= accepts.
systemd_time_from_rfc3339() {
  date -u -d "$1" '+%Y-%m-%d %H:%M:%S UTC'
}

# shopops-zaid.duckdns.org -> shopops-zaid
duckdns_subdomain() {
  [[ $1 == *.duckdns.org ]] || return 1
  printf '%s\n' "${1%.duckdns.org}"
}

# The host directory behind the db-backups volume: <root>/pvc-<id>_shopops_db-backups.
# Fails unless exactly one exists.
backup_dir_on_host() {
  local -a matches
  shopt -s nullglob
  matches=("$1"/*_shopops_db-backups)
  shopt -u nullglob
  [[ ${#matches[@]} -eq 1 ]] || return 1
  printf '%s\n' "${matches[0]}"
}

# A parameter holds a value once it is something other than Terraform's placeholder.
param_has_value() {
  [[ -n ${1:-} && $1 != unset ]]
}

param_get() {
  aws ssm get-parameter --region "$AWS_REGION" --name "$1" --with-decryption \
    --query Parameter.Value --output text
}

imds_get() { # path below /latest/meta-data/ (IMDSv2)
  local token
  token=$(curl -fsS --max-time 5 -X PUT http://169.254.169.254/latest/api/token \
    -H 'X-aws-ec2-metadata-token-ttl-seconds: 60')
  curl -fsS --max-time 5 -H "X-aws-ec2-metadata-token: $token" \
    "http://169.254.169.254/latest/meta-data/$1"
}

public_ipv4() { imds_get public-ipv4; }

wait_until() { # seconds description command...
  local limit=$1 what=$2 deadline
  shift 2
  deadline=$(($(date +%s) + limit))
  until "$@" > /dev/null 2>&1; do
    if (($(date +%s) >= deadline)); then
      echo "Gave up waiting for $what after ${limit}s" >&2
      return 1
    fi
    sleep 5
  done
  echo "Ready: $what"
}

load_env() {
  [[ -r $ENV_FILE ]] || { echo "$ENV_FILE is missing" >&2; return 1; }
  set -a
  # shellcheck source=/dev/null
  source "$ENV_FILE"
  set +a
  local name
  for name in HOSTNAME_FQDN WEEK_ENDS_AT AWS_REGION BACKUP_BUCKET PARAM_SEALING_CRT \
    PARAM_SEALING_KEY PARAM_DUCKDNS_TOKEN REPO_URL K3S_VERSION HELM_VERSION \
    SEALED_SECRETS_CHART_VERSION CERT_MANAGER_VERSION KPS_CHART_VERSION ARGOCD_VERSION; do
    [[ -n ${!name:-} ]] || { echo "$ENV_FILE does not set $name" >&2; return 1; }
  done
}

# ---------------------------------------------------------------- systemd units

week_end_service_unit() {
  cat << 'EOF'
[Unit]
Description=ShopOps cloud week: the week is over, stop the instance

[Service]
Type=oneshot
ExecStart=/usr/bin/systemctl poweroff
EOF
}

week_end_timer_unit() { # "YYYY-MM-DD HH:MM:SS UTC"
  cat << EOF
[Unit]
Description=ShopOps cloud week: stop the instance when the week ends

[Timer]
OnCalendar=$1
Persistent=true

[Install]
WantedBy=timers.target
EOF
}

duckdns_service_unit() {
  cat << EOF
[Unit]
Description=ShopOps cloud week: point the DuckDNS name at this instance
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
ExecStart=$SCRIPT_PATH duckdns-update
Restart=on-failure
RestartSec=30

[Install]
WantedBy=multi-user.target
EOF
}

backup_sync_service_unit() {
  cat << EOF
[Unit]
Description=ShopOps cloud week: copy new database dumps to S3

[Service]
Type=oneshot
ExecStart=$SCRIPT_PATH backup-sync
EOF
}

backup_sync_timer_unit() {
  cat << 'EOF'
[Unit]
Description=ShopOps cloud week: copy new database dumps to S3 every hour

[Timer]
OnCalendar=hourly
Persistent=true

[Install]
WantedBy=timers.target
EOF
}

# ---------------------------------------------------------------- jobs systemd runs

# Exit 75 (try again later) while the token is still Terraform's placeholder, or when
# DuckDNS cannot be reached: systemd starts this again 30 seconds later.
duckdns_update() {
  local token ip name answer
  token=$(param_get "$PARAM_DUCKDNS_TOKEN") || return 75
  if ! param_has_value "$token"; then
    echo "The DuckDNS token is not saved in Parameter Store yet; trying again later."
    return 75
  fi
  ip=$(public_ipv4) || return 75
  name=$(duckdns_subdomain "$HOSTNAME_FQDN") || return 1
  # The URL carries the token, so curl reads it from stdin (--config -): it never
  # appears in a process list or in a log.
  answer=$(printf 'url = "https://www.duckdns.org/update?domains=%s&token=%s&ip=%s"\n' \
    "$name" "$token" "$ip" | curl -fsS --max-time 20 --config -) || return 75
  if [[ $answer != OK ]]; then
    echo "DuckDNS answered '$answer'; trying again later."
    return 75
  fi
  echo "DuckDNS: $HOSTNAME_FQDN now points at $ip"
}

backup_sync_to_s3() {
  local dir
  if ! dir=$(backup_dir_on_host "$K3S_STORAGE"); then
    echo "No db-backups volume yet: nothing to copy."
    return 0
  fi
  aws s3 sync "$dir" "s3://$BACKUP_BUCKET/db-backups/" --region "$AWS_REGION" --only-show-errors
  echo "Dumps in $dir copied to s3://$BACKUP_BUCKET/db-backups/"
}

backup_fetch_from_s3() {
  local dir
  if ! dir=$(backup_dir_on_host "$K3S_STORAGE"); then
    echo "The db-backups volume does not exist yet. Wait until Argo CD has synced shopops-cloud." >&2
    return 1
  fi
  aws s3 sync "s3://$BACKUP_BUCKET/db-backups/" "$dir" --region "$AWS_REGION" --only-show-errors
  ls -l "$dir"
}

# ---------------------------------------------------------------- first-boot steps

install_week_end_timer() {
  local when
  when=$(systemd_time_from_rfc3339 "$WEEK_ENDS_AT")
  if (($(date -u -d "$WEEK_ENDS_AT" +%s) <= $(date -u +%s))); then
    step "The week ended at $when: stopping the instance now"
    systemctl poweroff
    exit 0
  fi
  week_end_service_unit > /etc/systemd/system/shopops-week-end.service
  week_end_timer_unit "$when" > /etc/systemd/system/shopops-week-end.timer
  systemctl daemon-reload
  systemctl enable --now shopops-week-end.timer
  step "The instance stops itself at $when"
}

install_packages() {
  step "Packages: git, unzip and the AWS CLI"
  local dir
  export DEBIAN_FRONTEND=noninteractive
  # On a first boot Ubuntu's own updates often hold the package lock: wait for it.
  apt-get -o DPkg::Lock::Timeout=600 update -qq
  apt-get -o DPkg::Lock::Timeout=600 install -y -qq git unzip > /dev/null
  dir=$(mktemp -d)
  curl -fsSL -o "$dir/awscliv2.zip" https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip
  unzip -q "$dir/awscliv2.zip" -d "$dir"
  "$dir/aws/install" --update > /dev/null
  rm -rf "$dir"
  aws --version
}

install_duckdns_service() {
  step "DuckDNS: $HOSTNAME_FQDN follows this instance's IP on every boot"
  duckdns_service_unit > /etc/systemd/system/shopops-duckdns.service
  systemctl daemon-reload
  systemctl enable shopops-duckdns.service
  systemctl start --no-block shopops-duckdns.service
}

install_k3s() {
  step "k3s $K3S_VERSION"
  curl -sfL https://get.k3s.io | INSTALL_K3S_VERSION="$K3S_VERSION" sh -s - server \
    --node-name shopops-cloud --write-kubeconfig-mode 600 --secrets-encryption
  wait_until 300 "the Kubernetes API" kubectl get --raw /readyz
  wait_until 300 "the node" kubectl wait --for=condition=Ready node/shopops-cloud --timeout=10s
  wait_until 300 "Traefik's resource types" kubectl get crd middlewares.traefik.io
}

install_helm() {
  step "Helm $HELM_VERSION"
  local dir tarball
  dir=$(mktemp -d)
  tarball="helm-$HELM_VERSION-linux-amd64.tar.gz"
  curl -fsSL -o "$dir/$tarball" "https://get.helm.sh/$tarball"
  curl -fsSL -o "$dir/$tarball.sha256sum" "https://get.helm.sh/$tarball.sha256sum"
  (cd "$dir" && sha256sum -c "$tarball.sha256sum")
  tar -xzf "$dir/$tarball" -C "$dir"
  install -m 0755 "$dir/linux-amd64/helm" /usr/local/bin/helm
  rm -rf "$dir"
  helm version --short
}

clone_repo() {
  step "The ShopOps repository (main)"
  rm -rf "$REPO_DIR"
  git clone --quiet --depth 1 --branch main "$REPO_URL" "$REPO_DIR"
  git -C "$REPO_DIR" log -1 --format='%h %s'
}

# Prints "saved" or "placeholder". Fails if Parameter Store cannot be read: a key must
# never be replaced because of a network error.
sealing_key_state() {
  local crt key
  crt=$(param_get "$PARAM_SEALING_CRT") || return 1
  key=$(param_get "$PARAM_SEALING_KEY") || return 1
  if param_has_value "$crt" && param_has_value "$key"; then
    echo saved
  else
    echo placeholder
  fi
}

sealing_key_secret_name() {
  local name
  name=$(kubectl -n kube-system get secret -l "$SEALING_LABEL=active" -o name | head -n 1)
  [[ -n $name ]] || return 1
  printf '%s\n' "$name"
}

# A rebuilt server gets the saved key back before the controller starts, so the sealed
# values in Git open again without a new commit.
sealing_key_restore() {
  local dir
  dir=$(mktemp -d)
  param_get "$PARAM_SEALING_CRT" > "$dir/tls.crt"
  param_get "$PARAM_SEALING_KEY" > "$dir/tls.key"
  kubectl -n kube-system create secret tls sealed-secrets-key-restored \
    --cert="$dir/tls.crt" --key="$dir/tls.key" --dry-run=client -o yaml | kubectl apply -f - > /dev/null
  kubectl -n kube-system label secret sealed-secrets-key-restored "$SEALING_LABEL=active" --overwrite > /dev/null
  rm -rf "$dir"
}

# The very first boot: save the key the controller created. The AWS CLI reads both halves
# from files (file://), so they never appear in a process list.
sealing_key_save() {
  local dir name
  dir=$(mktemp -d)
  name=$(sealing_key_secret_name)
  kubectl -n kube-system get "$name" -o jsonpath='{.data.tls\.crt}' | base64 -d > "$dir/tls.crt"
  kubectl -n kube-system get "$name" -o jsonpath='{.data.tls\.key}' | base64 -d > "$dir/tls.key"
  aws ssm put-parameter --region "$AWS_REGION" --name "$PARAM_SEALING_CRT" --type SecureString \
    --overwrite --value "file://$dir/tls.crt" > /dev/null
  aws ssm put-parameter --region "$AWS_REGION" --name "$PARAM_SEALING_KEY" --type SecureString \
    --overwrite --value "file://$dir/tls.key" > /dev/null
  rm -rf "$dir"
}

install_sealed_secrets() {
  local state
  state=$(sealing_key_state)
  if [[ $state == saved ]]; then
    step "Sealed Secrets: restoring the saved cloud key"
    sealing_key_restore
  else
    step "Sealed Secrets: first boot ever, the controller creates the cloud key"
  fi
  helm repo add sealed-secrets https://bitnami.github.io/sealed-secrets --force-update > /dev/null
  helm upgrade --install sealed-secrets sealed-secrets/sealed-secrets -n kube-system \
    --version "$SEALED_SECRETS_CHART_VERSION" --set-string fullnameOverride=sealed-secrets-controller \
    --wait --timeout 5m
  if [[ $state == placeholder ]]; then
    wait_until 180 "the new sealing key" sealing_key_secret_name
    sealing_key_save
    step "Sealed Secrets: the cloud key is saved in Parameter Store"
  fi
}

install_cert_manager() {
  step "cert-manager $CERT_MANAGER_VERSION"
  helm upgrade --install cert-manager oci://quay.io/jetstack/charts/cert-manager \
    --version "$CERT_MANAGER_VERSION" -n cert-manager --create-namespace \
    --set crds.enabled=true --wait --timeout 5m
}

install_monitoring() {
  step "kube-prometheus-stack $KPS_CHART_VERSION"
  helm repo add prometheus-community https://prometheus-community.github.io/helm-charts \
    --force-update > /dev/null
  helm upgrade --install monitoring prometheus-community/kube-prometheus-stack \
    --version "$KPS_CHART_VERSION" -n monitoring --create-namespace \
    -f "$REPO_DIR/k8s/monitoring/values.yaml" --wait --timeout 15m
}

install_argocd() {
  step "Argo CD $ARGOCD_VERSION"
  kubectl create namespace argocd --dry-run=client -o yaml | kubectl apply -f - > /dev/null
  kubectl apply -n argocd --server-side --force-conflicts \
    -f "https://raw.githubusercontent.com/argoproj/argo-cd/$ARGOCD_VERSION/manifests/install.yaml" > /dev/null
  kubectl -n argocd wait --for=condition=Available deployment --all --timeout=600s
  kubectl -n argocd rollout status statefulset/argocd-application-controller --timeout=600s
}

hand_app_to_argocd() {
  step "Argo CD takes over: shopops-cloud follows main"
  kubectl apply -f "$REPO_DIR/argocd/shopops-cloud-app.yaml"
}

install_backup_sync() {
  step "Backups: new dumps go to s3://$BACKUP_BUCKET/db-backups/ every hour"
  backup_sync_service_unit > /etc/systemd/system/shopops-backup-sync.service
  backup_sync_timer_unit > /etc/systemd/system/shopops-backup-sync.timer
  printf '#!/bin/sh\nexec %s fetch-backups\n' "$SCRIPT_PATH" > /usr/local/bin/shopops-fetch-backups
  chmod 0755 /usr/local/bin/shopops-fetch-backups
  systemctl daemon-reload
  systemctl enable --now shopops-backup-sync.timer
}

finish() { # start time in epoch seconds
  local ended took
  ended=$(date -u +%s)
  took=$((ended - $1))
  printf 'started=%s\nended=%s\nseconds=%s\n' "$(date -u -d "@$1" +%FT%TZ)" \
    "$(date -u -d "@$ended" +%FT%TZ)" "$took" > "$STATE_DIR/first-boot.done"
  step "First boot done in $((took / 60)) min $((took % 60)) s. Argo CD now deploys shopops-cloud from Git."
}

main() {
  local started
  started=$(date -u +%s)
  export HOME=/root
  mkdir -p "$STATE_DIR"
  touch "$LOG"
  chmod 0600 "$LOG"
  exec > >(tee -a "$LOG") 2>&1
  step "ShopOps cloud week: first boot"
  load_env
  install_week_end_timer
  install_packages
  install_duckdns_service
  install_k3s
  install_helm
  clone_repo
  install_sealed_secrets
  install_cert_manager
  install_monitoring
  install_argocd
  hand_app_to_argocd
  install_backup_sync
  finish "$started"
}

run() {
  case "${1:-first-boot}" in
    first-boot) main ;;
    duckdns-update) load_env && duckdns_update ;;
    backup-sync) load_env && backup_sync_to_s3 ;;
    fetch-backups) load_env && backup_fetch_from_s3 ;;
    *)
      echo "usage: $0 [first-boot | duckdns-update | backup-sync | fetch-backups]" >&2
      return 64
      ;;
  esac
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  run "$@"
fi
