#!/bin/bash
# Lightweight disk and service health check for bare-metal CI nodes.
# Exits 0 when healthy, 1 when any check fails.
# If CI_ALERT_WEBHOOK_URL is set (via environment or --alerts-env), posts a
# generic JSON {"text": "..."} alert (with optional Bearer auth via
# CI_ALERT_WEBHOOK_TOKEN). When --state-file is set, only posts on
# healthy -> unhealthy transitions so periodic timers do not spam.
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: ./runners/check-health.sh [OPTIONS]

Options:
  --data-dir DIR         CI data directory to check disk usage on (default: /srv/ci).
  --disk-threshold PCT   Alert when disk usage % is >= PCT (default: 75).
  --alerts-env FILE      Optional env file defining CI_ALERT_WEBHOOK_URL and optional
                         CI_ALERT_WEBHOOK_TOKEN (default: /etc/ci-up/alerts.env).
  --state-file FILE      Track healthy/unhealthy state in FILE and alert only on
                         healthy -> unhealthy transitions (env: CI_HEALTH_STATE_FILE).
  --always-alert         Send alert whenever unhealthy, ignoring --state-file deduplication.
  --dry-run              Run checks and print alert payload without posting or modifying state.
  -h, --help             Show this help message.
EOF
}

DATA_DIR=/srv/ci
DISK_THRESHOLD=75
ALERTS_ENV=/etc/ci-up/alerts.env
STATE_FILE=${CI_HEALTH_STATE_FILE:-}
ALWAYS_ALERT=0
DRY_RUN=0

while (( $# )); do
  case $1 in
    --data-dir) shift; DATA_DIR=${1:-} ;;
    --data-dir=*) DATA_DIR=${1#--data-dir=} ;;
    --disk-threshold) shift; DISK_THRESHOLD=${1:-} ;;
    --disk-threshold=*) DISK_THRESHOLD=${1#--disk-threshold=} ;;
    --alerts-env) shift; ALERTS_ENV=${1:-} ;;
    --alerts-env=*) ALERTS_ENV=${1#--alerts-env=} ;;
    --state-file) shift; STATE_FILE=${1:-} ;;
    --state-file=*) STATE_FILE=${1#--state-file=} ;;
    --always-alert) ALWAYS_ALERT=1 ;;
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
if [[ -n $STATE_FILE && $STATE_FILE != /* ]]; then
  printf 'Error: --state-file must be an absolute path.\n' >&2
  exit 64
fi

if [[ -r $ALERTS_ENV ]]; then
  saved_url=${CI_ALERT_WEBHOOK_URL:-}
  saved_token=${CI_ALERT_WEBHOOK_TOKEN:-}
  # shellcheck source=/dev/null
  source "$ALERTS_ENV"
  [[ -n $saved_url ]] && CI_ALERT_WEBHOOK_URL=$saved_url
  [[ -n $saved_token ]] && CI_ALERT_WEBHOOK_TOKEN=$saved_token
fi

write_state() {
  local value=$1
  [[ -z $STATE_FILE ]] && return 0
  (( DRY_RUN )) && return 0
  mkdir -p "$(dirname -- "$STATE_FILE")"
  printf '%s\n' "$value" > "$STATE_FILE"
}

read_state() {
  if [[ -n $STATE_FILE && -r $STATE_FILE ]]; then
    tr -d '[:space:]' < "$STATE_FILE"
  fi
}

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
  write_state healthy
  printf 'OK %s: %s disk and CI services healthy\n' "$host" "$DATA_DIR"
  exit 0
fi

msg="CI node ${host} health alert:"
for item in "${issues[@]}"; do
  msg="${msg}"$'\n'"- ${item}"
done
printf '%s\n' "$msg" >&2

prev_state=$(read_state)
should_alert=1
if [[ -n $STATE_FILE ]] && (( ! ALWAYS_ALERT )) && [[ $prev_state == unhealthy ]]; then
  should_alert=0
fi

if (( ! should_alert )); then
  printf 'Health state already unhealthy (%s); suppressing repeat alert.\n' "$STATE_FILE" >&2
  exit 1
fi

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
    curl_args=(-fsS --max-time 20 -X POST -H 'Content-Type: application/json' -d "$payload")
    if [[ -n ${CI_ALERT_WEBHOOK_TOKEN:-} ]]; then
      escaped_tok=${CI_ALERT_WEBHOOK_TOKEN//\\/\\\\}
      escaped_tok=${escaped_tok//\"/\\\"}
      if printf 'header = "Authorization: Bearer %s"\n' "$escaped_tok" | curl "${curl_args[@]}" -K - "$CI_ALERT_WEBHOOK_URL" >/dev/null; then
        write_state unhealthy
      else
        printf 'Warning: failed to deliver health alert webhook.\n' >&2
      fi
    elif curl "${curl_args[@]}" "$CI_ALERT_WEBHOOK_URL" >/dev/null; then
      write_state unhealthy
    else
      printf 'Warning: failed to deliver health alert webhook.\n' >&2
    fi
  fi
else
  write_state unhealthy
fi

exit 1
