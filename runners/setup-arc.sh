#!/bin/bash
# Deploy GitHub Actions Runner Controller (ARC) + an ephemeral dind runner scale set
# on single-node k3s with host-local NVMe cache mounts.
#
# No repository URLs, org names, or credentials are stored in this repo; pass them via
# flags and environment variables at runtime.
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: ./runners/setup-arc.sh --url https://github.com/OWNER[/REPO] [OPTIONS]

Required:
  --url URL                    GitHub repository or organization URL to register runners against.

Authentication (provide via environment variables unless using --dry-run):
  GITHUB_PAT                   Fine-grained or classic PAT with repo/org Actions runner permissions.
  -- or GitHub App --
  GITHUB_APP_ID                GitHub App ID
  GITHUB_APP_INSTALLATION_ID   GitHub App Installation ID
  GITHUB_APP_PRIVATE_KEY_FILE  Path to the GitHub App .pem private key file

Options:
  --name NAME                  Runner scale set name / `runs-on:` label (default: ci-runners).
  --namespace NS               Kubernetes namespace for runner pods (default: arc-runners).
  --controller-namespace NS    Kubernetes namespace for ARC controller (default: arc-systems).
  --min-runners N              Warm idle runners to keep ready (default: 0; set 1 for instant pickup & GitHub API HA probes).
  --max-runners N              Max concurrent runner pods on this host (default: 12).
  --image IMAGE                Runner container image (default: ghcr.io/actions/actions-runner:latest).
  --data-dir DIR               Host NVMe cache base directory (default: /srv/ci).
  --registry-mirror URL        Optional local Docker mirror URL for DinD (e.g. http://10.43.0.1:5000).
  --dry-run                    Print the generated Helm values YAML and commands without applying.
  -h, --help                   Show this help message.
EOF
}

GITHUB_URL=
SCALE_SET_NAME=ci-runners
RUNNER_NS=arc-runners
CONTROLLER_NS=arc-systems
MIN_RUNNERS=0
MAX_RUNNERS=12
RUNNER_IMAGE=ghcr.io/actions/actions-runner:latest
DATA_DIR=/srv/ci
REGISTRY_MIRROR=
DRY_RUN=0

while (( $# )); do
  case $1 in
    --url) shift; GITHUB_URL=${1:-} ;;
    --url=*) GITHUB_URL=${1#--url=} ;;
    --name) shift; SCALE_SET_NAME=${1:-} ;;
    --name=*) SCALE_SET_NAME=${1#--name=} ;;
    --namespace) shift; RUNNER_NS=${1:-} ;;
    --namespace=*) RUNNER_NS=${1#--namespace=} ;;
    --controller-namespace) shift; CONTROLLER_NS=${1:-} ;;
    --controller-namespace=*) CONTROLLER_NS=${1#--controller-namespace=} ;;
    --min-runners) shift; MIN_RUNNERS=${1:-} ;;
    --min-runners=*) MIN_RUNNERS=${1#--min-runners=} ;;
    --max-runners) shift; MAX_RUNNERS=${1:-} ;;
    --max-runners=*) MAX_RUNNERS=${1#--max-runners=} ;;
    --image) shift; RUNNER_IMAGE=${1:-} ;;
    --image=*) RUNNER_IMAGE=${1#--image=} ;;
    --data-dir) shift; DATA_DIR=${1:-} ;;
    --data-dir=*) DATA_DIR=${1#--data-dir=} ;;
    --registry-mirror) shift; REGISTRY_MIRROR=${1:-} ;;
    --registry-mirror=*) REGISTRY_MIRROR=${1#--registry-mirror=} ;;
    --dry-run) DRY_RUN=1 ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; exit 64 ;;
  esac
  shift
done

if [[ -z $GITHUB_URL ]] || [[ $GITHUB_URL != https://github.com/* ]]; then
  printf 'Error: --url must be a https://github.com/OWNER or https://github.com/OWNER/REPO URL.\n' >&2
  exit 64
fi
if [[ ! $SCALE_SET_NAME =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]]; then
  printf 'Error: --name must be lowercase alphanumeric/hyphens (e.g. ci-runners).\n' >&2
  exit 64
fi
if [[ ! $MIN_RUNNERS =~ ^[0-9]+$ || ! $MAX_RUNNERS =~ ^[0-9]+$ ]] || (( MAX_RUNNERS < 1 || MIN_RUNNERS > MAX_RUNNERS )); then
  printf 'Error: invalid --min-runners (%s) or --max-runners (%s).\n' "$MIN_RUNNERS" "$MAX_RUNNERS" >&2
  exit 64
fi
if [[ $DATA_DIR != /* ]]; then
  printf 'Error: --data-dir must be an absolute path.\n' >&2
  exit 64
fi

SECRET_NAME="${SCALE_SET_NAME}-github-auth"

render_values() {
  cat <<EOF
githubConfigUrl: "${GITHUB_URL}"
githubConfigSecret: "${SECRET_NAME}"
minRunners: ${MIN_RUNNERS}
maxRunners: ${MAX_RUNNERS}

# Define the full dind pod spec directly (matching ARC 0.15+ native sidecar layout)
# so custom cache mounts and optional --registry-mirror never duplicate chart volumes.
template:
  spec:
    restartPolicy: Never
    # Balance concurrent runner pods across nodes automatically in multi-node k3s clusters.
    topologySpreadConstraints:
      - maxSkew: 1
        topologyKey: kubernetes.io/hostname
        whenUnsatisfiable: ScheduleAnyway
        labelSelector:
          matchLabels:
            actions.github.com/scale-set-name: "${SCALE_SET_NAME}"
    initContainers:
      - name: init-dind-externals
        image: "${RUNNER_IMAGE}"
        imagePullPolicy: IfNotPresent
        command: ["cp"]
        args: ["-r", "/home/runner/externals/.", "/home/runner/tmpDir/"]
        volumeMounts:
          - name: dind-externals
            mountPath: /home/runner/tmpDir
      - name: dind
        image: docker:dind
        args:
          - dockerd
          - --host=unix:///var/run/docker.sock
          - --group=\$(DOCKER_GROUP_GID)
EOF
  if [[ -n $REGISTRY_MIRROR ]]; then
    cat <<EOF
          - --registry-mirror=${REGISTRY_MIRROR}
EOF
  fi
  cat <<EOF
        env:
          - name: DOCKER_GROUP_GID
            value: "123"
        securityContext:
          privileged: true
        restartPolicy: Always
        startupProbe:
          exec:
            command: ["docker", "info"]
          initialDelaySeconds: 0
          failureThreshold: 24
          periodSeconds: 5
        volumeMounts:
          - name: work
            mountPath: /home/runner/_work
          - name: dind-sock
            mountPath: /var/run
          - name: dind-externals
            mountPath: /home/runner/externals
    containers:
      - name: runner
        image: "${RUNNER_IMAGE}"
        imagePullPolicy: IfNotPresent
        command: ["/home/runner/run.sh"]
        env:
          - name: DOCKER_HOST
            value: unix:///var/run/docker.sock
          - name: RUNNER_WAIT_FOR_DOCKER_IN_SECONDS
            value: "120"
          - name: PNPM_STORE_DIR
            value: /cache/pnpm
          - name: npm_config_store_dir
            value: /cache/pnpm
          - name: pnpm_config_store_dir
            value: /cache/pnpm
          - name: UV_CACHE_DIR
            value: /cache/uv
          - name: PLAYWRIGHT_BROWSERS_PATH
            value: /cache/playwright
          - name: RUNNER_TOOL_CACHE
            value: /cache/toolcache
        volumeMounts:
          - name: work
            mountPath: /home/runner/_work
          - name: dind-sock
            mountPath: /var/run
          - name: cache-pnpm
            mountPath: /cache/pnpm
          - name: cache-uv
            mountPath: /cache/uv
          - name: cache-playwright
            mountPath: /cache/playwright
          - name: cache-toolcache
            mountPath: /cache/toolcache
          - name: cache-next
            mountPath: /cache/next
    volumes:
      - name: work
        emptyDir: {}
      - name: dind-sock
        emptyDir: {}
      - name: dind-externals
        emptyDir: {}
      - name: cache-pnpm
        hostPath:
          path: "${DATA_DIR}/cache/pnpm"
          type: DirectoryOrCreate
      - name: cache-uv
        hostPath:
          path: "${DATA_DIR}/cache/uv"
          type: DirectoryOrCreate
      - name: cache-playwright
        hostPath:
          path: "${DATA_DIR}/cache/playwright"
          type: DirectoryOrCreate
      - name: cache-toolcache
        hostPath:
          path: "${DATA_DIR}/cache/toolcache"
          type: DirectoryOrCreate
      - name: cache-next
        hostPath:
          path: "${DATA_DIR}/cache/next"
          type: DirectoryOrCreate
EOF
}

if (( DRY_RUN )); then
  printf '# Dry run: generated Helm values for %s (namespace: %s)\n' "$SCALE_SET_NAME" "$RUNNER_NS"
  render_values
  exit 0
fi

for cmd in kubectl helm; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    printf 'Error: %s not found. Run ./bootstrap.sh --with-k3s first.\n' "$cmd" >&2
    exit 1
  fi
done

export KUBECONFIG=${KUBECONFIG:-/etc/rancher/k3s/k3s.yaml}

if [[ -z ${GITHUB_PAT:-} ]] &&
   [[ -z ${GITHUB_APP_ID:-} || -z ${GITHUB_APP_INSTALLATION_ID:-} || -z ${GITHUB_APP_PRIVATE_KEY_FILE:-} ]]; then
  printf 'Error: set GITHUB_PAT or (GITHUB_APP_ID + GITHUB_APP_INSTALLATION_ID + GITHUB_APP_PRIVATE_KEY_FILE).\n' >&2
  exit 64
fi

printf 'Installing/upgrading ARC controller in namespace %s...\n' "$CONTROLLER_NS"
helm upgrade --install arc \
  --namespace "$CONTROLLER_NS" \
  --create-namespace \
  oci://ghcr.io/actions/actions-runner-controller-charts/gha-runner-scale-set-controller

kubectl create namespace "$RUNNER_NS" --dry-run=client -o yaml | kubectl apply -f -

if [[ -n ${GITHUB_PAT:-} ]]; then
  kubectl -n "$RUNNER_NS" create secret generic "$SECRET_NAME" \
    --from-literal=github_token="$GITHUB_PAT" \
    --dry-run=client -o yaml | kubectl apply -f -
else
  [[ -r $GITHUB_APP_PRIVATE_KEY_FILE ]] || { printf 'Error: cannot read %s\n' "$GITHUB_APP_PRIVATE_KEY_FILE" >&2; exit 1; }
  kubectl -n "$RUNNER_NS" create secret generic "$SECRET_NAME" \
    --from-literal=github_app_id="$GITHUB_APP_ID" \
    --from-literal=github_app_installation_id="$GITHUB_APP_INSTALLATION_ID" \
    --from-file=github_app_private_key="$GITHUB_APP_PRIVATE_KEY_FILE" \
    --dry-run=client -o yaml | kubectl apply -f -
fi

work=$(mktemp -d "${TMPDIR:-/tmp}/ci-up-arc.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
render_values > "$work/values.yaml"

printf 'Installing/upgrading runner scale set %s in namespace %s...\n' "$SCALE_SET_NAME" "$RUNNER_NS"
helm upgrade --install "$SCALE_SET_NAME" \
  --namespace "$RUNNER_NS" \
  -f "$work/values.yaml" \
  oci://ghcr.io/actions/actions-runner-controller-charts/gha-runner-scale-set

printf '\nDone. Target this runner set in GitHub Actions with:\n'
printf '  runs-on: %s\n' "$SCALE_SET_NAME"
printf 'Check status with:\n'
printf '  kubectl -n %s get pods\n' "$RUNNER_NS"
