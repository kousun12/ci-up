#!/bin/bash
# Build the local ARC runner container image and import it into k3s containerd.
# Run this on every k3s node (server and agents) that schedules local-image runner pods.
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: ./runners/build-runner-image.sh [OPTIONS]

Options:
  --tag IMAGE            Image tag to build and import (default: ci-runner:local).
  --dockerfile PATH      Dockerfile path (default: <repo>/runners/Dockerfile.runner).
  --build-arg KEY=VALUE  Pass a --build-arg to docker build (repeatable).
  --no-import            Build in Docker only; skip importing into k3s containerd.
  --dry-run              Print commands without building or importing.
  -h, --help             Show this help message.
EOF
}

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
TAG=ci-runner:local
DOCKERFILE="$ROOT/runners/Dockerfile.runner"
NO_IMPORT=0
DRY_RUN=0
BUILD_ARGS=()

while (( $# )); do
  case $1 in
    --tag) shift; TAG=${1:-} ;;
    --tag=*) TAG=${1#--tag=} ;;
    --dockerfile) shift; DOCKERFILE=${1:-} ;;
    --dockerfile=*) DOCKERFILE=${1#--dockerfile=} ;;
    --build-arg) shift; BUILD_ARGS+=(--build-arg "${1:-}") ;;
    --build-arg=*) BUILD_ARGS+=(--build-arg "${1#--build-arg=}") ;;
    --no-import) NO_IMPORT=1 ;;
    --dry-run) DRY_RUN=1 ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; exit 64 ;;
  esac
  shift
done

if [[ -z $TAG ]]; then
  printf 'Error: --tag must not be empty.\n' >&2
  exit 64
fi
if [[ ! -r $DOCKERFILE ]]; then
  printf 'Error: Dockerfile not readable: %s\n' "$DOCKERFILE" >&2
  exit 64
fi

run_root() {
  if (( EUID == 0 )); then
    "$@"
  else
    sudo "$@"
  fi
}

CONTEXT_DIR=$(cd -- "$(dirname -- "$DOCKERFILE")" && pwd -P)
build_cmd=(docker build -f "$DOCKERFILE" -t "$TAG")
if (( ${#BUILD_ARGS[@]} > 0 )); then
  build_cmd+=("${BUILD_ARGS[@]}")
fi
build_cmd+=("$CONTEXT_DIR")

if (( DRY_RUN )); then
  printf '[dry-run]'
  printf ' %q' "${build_cmd[@]}"
  printf '\n'
  if (( ! NO_IMPORT )); then
    printf '[dry-run] docker save %q | sudo k3s ctr images import -\n' "$TAG"
  fi
  exit 0
fi

printf 'Building %s from %s...\n' "$TAG" "$DOCKERFILE"
"${build_cmd[@]}"

if (( ! NO_IMPORT )); then
  if ! command -v k3s >/dev/null 2>&1; then
    printf 'Error: k3s not found; pass --no-import or install k3s first.\n' >&2
    exit 1
  fi
  printf 'Importing %s into k3s containerd...\n' "$TAG"
  docker save "$TAG" | run_root k3s ctr images import -
  run_root k3s ctr images ls -q | grep -F "$TAG"
fi
