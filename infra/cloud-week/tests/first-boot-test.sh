#!/usr/bin/env bash
# Tests for the parts of first-boot.sh that run anywhere: no AWS, no k3s, no root.
# Run from the repository root:  bash infra/cloud-week/tests/first-boot-test.sh
#
# The test replaces aws, curl and public_ipv4 with small functions. The script under test
# calls them, so ShellCheck cannot see those calls:
# shellcheck disable=SC2317,SC2329
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
script="$here/../first-boot.sh"
# shellcheck source=/dev/null
source "$script"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

fail() { printf 'FAIL %s\n' "$*" >&2; exit 1; }
pass() { printf 'ok   %s\n' "$*"; }

assert_eq() { # name expected actual
  [[ $2 == "$3" ]] || fail "$1: expected [$2], got [$3]"
  pass "$1"
}

assert_status() { # name expected-exit-status command...
  local name=$1 want=$2 got=0
  shift 2
  "$@" >/dev/null 2>&1 || got=$?
  [[ $got == "$want" ]] || fail "$name: exit status $got, expected $want"
  pass "$name"
}

assert_contains() { # name text expected-part
  [[ $2 == *"$3"* ]] || fail "$1: [$3] not found"
  pass "$1"
}

assert_not_contains() { # name text forbidden-part
  [[ $2 != *"$3"* ]] || fail "$1: [$3] must not appear"
  pass "$1"
}

# --- The end of the week, for systemd's OnCalendar= (always UTC) ---
assert_eq "end time given in UTC" "2026-12-18 13:00:00 UTC" "$(systemd_time_from_rfc3339 2026-12-18T13:00:00Z)"
assert_eq "end time given in Pakistan time" "2026-12-18 13:00:00 UTC" "$(systemd_time_from_rfc3339 2026-12-18T18:00:00+05:00)"

# --- The DuckDNS name ---
assert_eq "DuckDNS subdomain" "shopops-zaid" "$(duckdns_subdomain shopops-zaid.duckdns.org)"
assert_status "a name outside duckdns.org is refused" 1 duckdns_subdomain shop.example.com

# --- The db-backups volume on the host (k3s local-path storage) ---
mkdir -p "$tmp/none/pvc-9_default_db-backups" "$tmp/one/pvc-1_shopops_db-backups" \
  "$tmp/two/pvc-1_shopops_db-backups" "$tmp/two/pvc-2_shopops_db-backups"
assert_status "no backup volume yet (another namespace does not count)" 1 backup_dir_on_host "$tmp/none"
assert_eq "one backup volume" "$tmp/one/pvc-1_shopops_db-backups" "$(backup_dir_on_host "$tmp/one")"
assert_status "two backup volumes are ambiguous" 1 backup_dir_on_host "$tmp/two"

# --- Terraform's placeholder is not a value ---
assert_status "placeholder" 1 param_has_value unset
assert_status "empty" 1 param_has_value ""
assert_status "real value" 0 param_has_value "-----BEGIN CERTIFICATE-----"

# --- DuckDNS before the token is saved: exit 75, so systemd tries again ---
# The settings load_env reads on the instance. Only the sourced script uses them, so they
# are exported: otherwise ShellCheck reports them as unused (SC2034).
export HOSTNAME_FQDN=shopops-zaid.duckdns.org
export PARAM_DUCKDNS_TOKEN=/shopops/cloud-week/duckdns-token
export AWS_REGION=us-east-1
aws() { echo unset; }
curl() { echo "curl must not run while the token is unset" >&2; return 99; }
status=0
out=$(duckdns_update 2>&1) || status=$?
assert_eq "DuckDNS waits for the token" 75 "$status"
assert_not_contains "no token in the output" "$out" "token="

# --- DuckDNS with a token: the URL goes to curl on stdin, never into the output ---
aws() { echo test-token-123; }
public_ipv4() { echo 203.0.113.7; }
curl() { cat > "$tmp/curl-config"; echo OK; }
status=0
out=$(duckdns_update 2>&1) || status=$?
assert_eq "DuckDNS update succeeds" 0 "$status"
assert_contains "curl reads the URL from stdin" "$(cat "$tmp/curl-config")" \
  "domains=shopops-zaid&token=test-token-123&ip=203.0.113.7"
assert_not_contains "the token is not in the output" "$out" "test-token-123"

curl() { cat > /dev/null; echo KO; }
assert_status "DuckDNS answering KO is tried again" 75 duckdns_update
unset -f aws curl public_ipv4

# --- Secrets never reach a log or a process list ---
if grep -Eq '^[[:space:]]*set[[:space:]]+-[a-zA-Z]*x' "$script"; then
  fail "first-boot.sh must not use set -x: it would print the DuckDNS token"
fi
pass "no set -x"
code=$(grep -v '^[[:space:]]*#' "$script")
assert_contains "the DuckDNS URL goes to curl on stdin" "$code" "--config -"
assert_contains "the sealing key goes to the AWS CLI as a file" "$code" "file://"

# --- systemd units ---
timer=$(week_end_timer_unit "2026-12-18 13:00:00 UTC")
assert_contains "the week-end timer fires at the end" "$timer" "OnCalendar=2026-12-18 13:00:00 UTC"
assert_contains "the week-end timer survives reboots" "$timer" "Persistent=true"
unit=$(duckdns_service_unit)
assert_contains "DuckDNS runs on every boot" "$unit" "WantedBy=multi-user.target"
assert_contains "DuckDNS tries again after a failure" "$unit" "Restart=on-failure"
assert_contains "DuckDNS tries again every 30 seconds" "$unit" "RestartSec=30"

printf 'all first-boot tests passed\n'
