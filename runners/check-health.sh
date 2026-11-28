#!/bin/bash
# Lightweight disk and service health check for bare-metal CI nodes.
# Exits 0 when healthy, 1 when any check fails. If CI_ALERT_WEBHOOK_URL is set
# (via environment or --alerts-env), posts a generic JSON {"text": "..."} alert.
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: ./runners/check-health.sh [OPTIONS]

Options:
  --data-dir DIR         CI data directory to check disk usage on (default: /srv/ci).
  --disk-threshold PCT   Alert when disk usage % is >= PCT (default: 75).
  --alerts-env FILE      Optional env file defining CI_ALERT_WEBHOOK_URL (default: /etc/ci-up/alerts.env).
  --dry-run              Run checks and print alert payload without posting to any webhook.
  -h, --help             Show this help message.
EOF
}

DATA_DIR=/srv/ci
DISK_THRESHOLD=75
ALERTS_ENV=/etc/ci-up/alerts.env
DRY_RUN=0

while (( $# )); do
  case $1 in
    --data-dir) shift; DATA_DIR=${1:-} ;;
    --data-dir=*) DATA_DIR=${1#--data-dir=} ;;
    --disk-threshold) shift; DISK_THRESHOLD=${1:-} ;;
    --disk-threshold=*) DISK_THRESHOLD=${1#--disk-threshold=} ;;
    --alerts-env) shift; ALERTS_ENV=${1:-} ;;
    --alerts-env=*) ALERTS_ENV=${1#--alerts-env=} ;;
    --dry-run) DRY_RUN=1 ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; exit 64 ;;
  esac
  shift
done

if [[ $DATA_DIR != /* ]]; then
  printf 'Error: --data-dir must be an absolute path.\n' >&2
  exit 64
fi
if [[ ! $DISK_THRESHOLD =~ ^[0-9]+$ ]] || (( DISK_THRESHOLD < 1 || DISK_THRESHOLD > 99 )); then
  printf 'Error: --disk-threshold must be between 1 and 99 (got %s).\n' "$DISK_THRESHOLD" >&2
  exit 64
fi

if [[ -z ${CI_ALERT_WEBHOOK_URL:-} && -r $ALERTS_ENV ]]; then
  # shellcheck source=/dev/null
  source "$ALERTS_ENV"
fi

host=$(hostname -s 2>/dev/null || hostname)
issues=()

if [[ -d $DATA_DIR ]]; then
  used_pct=$(df -P "$DATA_DIR" | awk 'NR==2 {gsub(/%/, "", $5); print $5}')
  avail=$(df -h "$DATA_DIR" | awk 'NR==2 {print $4}')
  if [[ $used_pct =~ ^[0-9]+$ ]] && (( used_pct >= DISK_THRESHOLD )); then
    issues+=("$DATA_DIR disk usage is ${used_pct}% (threshold ${DISK_THRESHOLD}%, ${avail} free)")
  fi
else
  issues+=("$DATA_DIR directory does not exist")
fi

check_unit_if_installed() {
  local unit=$1
  command -v systemctl >/dev/null 2>&1 || return 0
  if systemctl list-unit-files "${unit}.service" 2>/dev/null | grep -Fq "${unit}.service"; then
    if ! systemctl is-active --quiet "${unit}.service"; then
      issues+=("systemd unit ${unit}.service is not active")
    fi
  fi
}

check_unit_if_installed docker
check_unit_if_installed tailscaled
check_unit_if_installed k3s
check_unit_if_installed k3s-agent

if (( ${#issues[@]} == 0 )); then
  printf 'OK %s: %s disk and CI services healthy\n' "$host" "$DATA_DIR"
  exit 0
fi

msg="CI node ${host} health alert:"
for item in "${issues[@]}"; do
  msg="${msg}"$'\n'"- ${item}"
done
printf '%s\n' "$msg" >&2

if [[ -n ${CI_ALERT_WEBHOOK_URL:-} ]]; then
  if command -v jq >/dev/null 2>&1; then
    payload=$(jq -cn --arg text "$msg" '{text: $text}')
  else
    escaped=${msg//\\/\\\\}
    escaped=${escaped//\"/\\\"}
    escaped=${escaped//$'\n'/\\n}
    payload="{\"text\":\"${escaped}\"}"
  fi
  if (( DRY_RUN )); then
    printf '[dry-run] Would POST to webhook: %s\n' "$payload"
  else
    curl -fsS -X POST -H 'Content-Type: application/json' -d "$payload" "$CI_ALERT_WEBHOOK_URL" >/dev/null || \
      printf 'Warning: failed to deliver health alert webhook.\n' >&2
  fi
fi

exit 1
