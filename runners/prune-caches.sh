#!/bin/bash
# Prune CI caches and stale container layers without removing pre-baked runner images.
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: ./runners/prune-caches.sh [OPTIONS]

Options:
  --data-dir DIR       Base CI data directory (default: /srv/ci).
  --next-days N        Remove unused .tar archives in cache/next older than N days (default: 14).
  --work-days N        Remove stale entries in work/ older than N days (default: 7).
  --docker-hours N     Prune unused Docker images and build cache older than N hours (default: 168).
  --dry-run            Print planned cleanup actions without deleting anything.
  -h, --help           Show this help message.
EOF
}

DATA_DIR=/srv/ci
NEXT_DAYS=14
WORK_DAYS=7
DOCKER_HOURS=168
DRY_RUN=0

while (( $# )); do
  case $1 in
    --data-dir) shift; DATA_DIR=${1:-} ;;
    --data-dir=*) DATA_DIR=${1#--data-dir=} ;;
    --next-days) shift; NEXT_DAYS=${1:-} ;;
    --next-days=*) NEXT_DAYS=${1#--next-days=} ;;
    --work-days) shift; WORK_DAYS=${1:-} ;;
    --work-days=*) WORK_DAYS=${1#--work-days=} ;;
    --docker-hours) shift; DOCKER_HOURS=${1:-} ;;
    --docker-hours=*) DOCKER_HOURS=${1#--docker-hours=} ;;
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
for num in "$NEXT_DAYS" "$WORK_DAYS" "$DOCKER_HOURS"; do
  if [[ ! $num =~ ^[0-9]+$ ]]; then
    printf 'Error: numeric option expected, got %s\n' "$num" >&2
    exit 64
  fi
done

# Ensure common user-installed tool paths are searched when invoked by systemd.
export PATH="/usr/local/bin:/usr/bin:/bin:$PATH"
for extra_bin in /root/.local/bin /home/*/.local/bin; do
  [[ -d $extra_bin ]] && export PATH="$extra_bin:$PATH"
done

run_cmd() {
  if (( DRY_RUN )); then
    printf '[dry-run]'
    printf ' %q' "$@"
    printf '\n'
  else
    "$@"
  fi
}

log_disk() {
  local label=$1
  if [[ -d $DATA_DIR ]]; then
    printf '%s (%s): ' "$label" "$DATA_DIR"
    df -h "$DATA_DIR" | awk 'NR==2 {print $3 " used / " $2 " (" $5 "), " $4 " free"}'
  fi
}

log_disk 'Disk before prune'

if [[ -d $DATA_DIR/cache/pnpm ]] && command -v pnpm >/dev/null 2>&1; then
  printf 'Pruning pnpm store in %s/cache/pnpm...\n' "$DATA_DIR"
  run_cmd env pnpm_config_store_dir="$DATA_DIR/cache/pnpm" pnpm store prune || true
fi

if [[ -d $DATA_DIR/cache/uv ]] && command -v uv >/dev/null 2>&1; then
  printf 'Pruning uv cache in %s/cache/uv...\n' "$DATA_DIR/cache/uv"
  run_cmd env UV_CACHE_DIR="$DATA_DIR/cache/uv" uv cache prune --ci || true
fi

# Use -mtime (not -atime) because NVMe data partitions are typically mounted noatime.
if [[ -d $DATA_DIR/cache/next ]]; then
  printf 'Pruning stale archives in %s/cache/next (partial >1d, tar >%sd)...\n' "$DATA_DIR" "$NEXT_DAYS"
  if (( DRY_RUN )); then
    find "$DATA_DIR/cache/next" -maxdepth 1 -type f -name '*.partial.*' -mtime +1 -print
    find "$DATA_DIR/cache/next" -maxdepth 1 -type f -name '*.tar' -mtime "+$NEXT_DAYS" -print
  else
    find "$DATA_DIR/cache/next" -maxdepth 1 -type f -name '*.partial.*' -mtime +1 -delete
    find "$DATA_DIR/cache/next" -maxdepth 1 -type f -name '*.tar' -mtime "+$NEXT_DAYS" -delete
  fi
fi

if [[ -d $DATA_DIR/work ]]; then
  printf 'Pruning stale work entries in %s/work (>%sd)...\n' "$DATA_DIR" "$WORK_DAYS"
  if (( DRY_RUN )); then
    find "$DATA_DIR/work" -mindepth 1 -maxdepth 1 -mtime "+$WORK_DAYS" -print
  else
    find "$DATA_DIR/work" -mindepth 1 -maxdepth 1 -mtime "+$WORK_DAYS" -exec rm -rf -- {} +
  fi
fi

if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
  printf 'Pruning unused Docker images and build cache older than %sh...\n' "$DOCKER_HOURS"
  run_cmd docker image prune -af --filter "until=${DOCKER_HOURS}h"
  run_cmd docker builder prune -af --filter "until=${DOCKER_HOURS}h"
fi

# Never run `k3s crictl rmi --prune` when minRunners=0: it would delete pre-baked
# local runner images (e.g. ci-runner:local) whenever no pod is running. Only remove
# untagged (<none>) image layers in containerd.
if command -v k3s >/dev/null 2>&1 && k3s crictl images >/dev/null 2>&1; then
  printf 'Pruning untagged k3s containerd images...\n'
  mapfile -t dangling_ids < <(k3s crictl images --no-trunc | awk '$1 == "<none>" && $2 == "<none>" {print $3}' | sort -u)
  if (( ${#dangling_ids[@]} > 0 )); then
    for img_id in "${dangling_ids[@]}"; do
      run_cmd k3s crictl rmi "$img_id" || true
    done
  fi
fi

log_disk 'Disk after prune'
