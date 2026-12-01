#!/bin/bash
# Bootstrap an Ubuntu 24.04+ bare-metal server as a fast CI/build node.
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: ./bootstrap.sh [OPTIONS]
       ./bootstrap.sh --doctor [--user NAME] [--data-dir DIR]

Options:
  --dry-run            Print planned changes without modifying the system or using the network.
  --user NAME          Non-root user for user-space tools, runtimes, and shell config (default: zo; created if missing).
  --hostname NAME      Set system hostname (hostnamectl, /etc/hosts, and Tailscale if signed in).
  --data-dir DIR       Base directory for CI caches and build data (default: /srv/ci).
  --with-k3s           Install k3s + Helm for Kubernetes-based ephemeral GitHub Actions runners (ARC).
  --harden-ssh         Disable SSH password auth (only if authorized_keys is present and non-empty).
  --skip-firewall      Do not configure UFW firewall rules.
  --skip-docker        Skip Docker Engine installation and daemon tuning.
  --skip-runtimes      Skip installing Node (nvm), pnpm, Bun, Python, and uv.
  --skip-prune-timer   Skip installing the weekly systemd cache-pruning timer.
  --doctor             Check installed tools, runtimes, Docker, Tailscale, and kernel tuning without changes.
  -h, --help           Show this help message.

Environment overrides:
  CI_USER              Default non-root user name when --user is omitted (default: "zo")
  CI_NODE_VERSIONS     Space-separated Node versions to install via nvm (default: "22 26.13.1")
  CI_NODE_DEFAULT      Default Node version (default: "26.13.1")
  CI_PNPM_VERSION      Global pnpm version (default: "11.28.9")
  CI_BUN_VERSION       Bun version (default: "1.4.3")
  CI_PYTHON_VERSIONS   Space-separated Python versions via uv (default: "3.12 3.13")
EOF
}

DRY_RUN=0
DOCTOR=0
WITH_K3S=0
HARDEN_SSH=0
SKIP_FIREWALL=0
SKIP_DOCKER=0
SKIP_RUNTIMES=0
SKIP_PRUNE_TIMER=0
HOSTNAME_TARGET=
DATA_DIR=/srv/ci
TARGET_USER=${CI_USER:-zo}
USER_EXPLICIT=${CI_USER:+1}
USER_EXPLICIT=${USER_EXPLICIT:-0}
TARGET_HOME=

while (( $# )); do
  case $1 in
    --dry-run) DRY_RUN=1 ;;
    --doctor) DOCTOR=1 ;;
    --with-k3s) WITH_K3S=1 ;;
    --harden-ssh) HARDEN_SSH=1 ;;
    --skip-firewall) SKIP_FIREWALL=1 ;;
    --skip-docker) SKIP_DOCKER=1 ;;
    --skip-runtimes) SKIP_RUNTIMES=1 ;;
    --skip-prune-timer) SKIP_PRUNE_TIMER=1 ;;
    --user)
      shift
      if (( ! $# )) || [[ -z $1 ]]; then usage >&2; exit 64; fi
      TARGET_USER=$1
      USER_EXPLICIT=1
      ;;
    --user=*)
      TARGET_USER=${1#--user=}
      if [[ -z $TARGET_USER ]]; then usage >&2; exit 64; fi
      USER_EXPLICIT=1
      ;;
    --hostname)
      shift
      if (( ! $# )) || [[ -z $1 ]]; then usage >&2; exit 64; fi
      HOSTNAME_TARGET=$1
      ;;
    --hostname=*)
      HOSTNAME_TARGET=${1#--hostname=}
      if [[ -z $HOSTNAME_TARGET ]]; then usage >&2; exit 64; fi
      ;;
    --data-dir)
      shift
      if (( ! $# )) || [[ -z $1 ]]; then usage >&2; exit 64; fi
      DATA_DIR=$1
      ;;
    --data-dir=*)
      DATA_DIR=${1#--data-dir=}
      if [[ -z $DATA_DIR ]]; then usage >&2; exit 64; fi
      ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; exit 64 ;;
  esac
  shift
done

if (( DOCTOR && (DRY_RUN || WITH_K3S || HARDEN_SSH || SKIP_FIREWALL || SKIP_DOCKER || SKIP_RUNTIMES || SKIP_PRUNE_TIMER) )) ||
   { (( DOCTOR )) && [[ -n $HOSTNAME_TARGET ]]; }; then
  usage >&2
  exit 64
fi

if (( ${#TARGET_USER} > 32 )) ||
   [[ $TARGET_USER == root ]] ||
   [[ ! $TARGET_USER =~ ^[a-z_][a-z0-9_-]*$ ]]; then
  printf 'Invalid --user: %s (use a non-root username: 1-32 lowercase letters, digits, _ or -).\n' "$TARGET_USER" >&2
  exit 64
fi

if [[ -n $HOSTNAME_TARGET ]]; then
  if (( ${#HOSTNAME_TARGET} > 63 )) ||
     [[ ! $HOSTNAME_TARGET =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?$ ]]; then
    printf 'Invalid hostname: %s (use 1-63 ASCII letters, digits, or internal hyphens).\n' "$HOSTNAME_TARGET" >&2
    exit 64
  fi
fi

if [[ $DATA_DIR != /* ]]; then
  printf 'Invalid --data-dir: %s (must be an absolute path).\n' "$DATA_DIR" >&2
  exit 64
fi

CI_NODE_VERSIONS=${CI_NODE_VERSIONS:-"22 26.13.1"}
CI_NODE_DEFAULT=${CI_NODE_DEFAULT:-"26.13.1"}
CI_PNPM_VERSION=${CI_PNPM_VERSION:-"11.28.9"}
CI_BUN_VERSION=${CI_BUN_VERSION:-"1.4.3"}
CI_PYTHON_VERSIONS=${CI_PYTHON_VERSIONS:-"3.12 3.13"}

if (( DRY_RUN )); then
  printf '%s\n' \
    '• Verify Ubuntu 24.04+ (Linux x86_64 or arm64).' \
    '• Install base packages, build toolchains, native CI libraries (libmagic, libpq, ffmpeg, Cairo/Pango), and headless Chromium/Playwright system libraries.' \
    '• Apply CI kernel sysctls (/etc/sysctl.d/99-ci-up.conf) and open-file/process limits (/etc/security/limits.d/99-ci-up-limits.conf).' \
    '• Enable unattended security upgrades.' \
    "• Ensure non-root user '$TARGET_USER' exists with passwordless sudo and synced SSH authorized_keys." \
    "• Create shared CI cache directories under $DATA_DIR/cache/{pnpm,uv,pip,bun,npm,next,playwright,toolcache,actions,registry}." \
    "• Set zsh as the login shell for '$TARGET_USER' and install managed zsh config + ~/.bash_aliases without overwriting existing configs." \
    "• Install GitHub CLI (gh), fx, k9s, ripgrep, jq, fzf, tmux, btop, and neofetch (user-space tools under '$TARGET_USER'); configure gh HTTPS git helper if signed in." \
    '• Install Tailscale from its official APT repository.'
  if (( ! SKIP_FIREWALL )); then
    printf '%s\n' '• Configure UFW firewall (deny inbound by default; allow OpenSSH and tailscale0).'
  fi
  if (( HARDEN_SSH )); then
    printf '%s\n' '• Disable SSH password authentication (only after verifying a non-empty authorized_keys file).'
  fi
  if (( ! SKIP_DOCKER )); then
    printf "• Install Docker Engine, Buildx, and Compose plugin; apply tuned /etc/docker/daemon.json and add '%s' to the docker group.\n" "$TARGET_USER"
  fi
  if (( ! SKIP_RUNTIMES )); then
    printf "• Install nvm + Node (%s, default %s), pnpm@%s, Bun %s, and uv + Python (%s) for '%s'.\n" \
      "$CI_NODE_VERSIONS" "$CI_NODE_DEFAULT" "$CI_PNPM_VERSION" "$CI_BUN_VERSION" "$CI_PYTHON_VERSIONS" "$TARGET_USER"
  fi
  if (( WITH_K3S )); then
    printf '%s\n' '• Install single-node k3s (without Traefik) and Helm for GitHub Actions Runner Controller (ARC).'
  fi
  if (( ! SKIP_PRUNE_TIMER )); then
    printf '• Install systemd cache-pruning (ci-up-prune.timer) and 15-minute health-check (ci-up-health.timer) timers for %s.\n' "$DATA_DIR"
  fi
  if [[ -n $HOSTNAME_TARGET ]]; then
    printf '• Set system hostname and Tailscale hostname (if signed in) to %s.\n' "$HOSTNAME_TARGET"
  fi
  exit 0
fi

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
warn() { printf 'Warning: %s\n' "$*" >&2; }

# shellcheck source=lib/system.sh
source "$ROOT/lib/system.sh"
# shellcheck source=lib/shell.sh
source "$ROOT/lib/shell.sh"
# shellcheck source=lib/install.sh
source "$ROOT/lib/install.sh"

if (( DOCTOR )); then
  if (( ! USER_EXPLICIT && EUID != 0 )); then
    TARGET_USER=$(id -un)
  fi
  # shellcheck source=lib/doctor.sh
  source "$ROOT/lib/doctor.sh"
  run_doctor
  exit $?
fi

require_ubuntu

WORK=$(mktemp -d "${TMPDIR:-/tmp}/ci-up.XXXXXXXX")
USER_STAGE=
cleanup() {
  rm -rf -- "$WORK"
  if [[ -n $USER_STAGE ]]; then
    run_root rm -rf -- "$USER_STAGE" 2>/dev/null || rm -rf -- "$USER_STAGE" 2>/dev/null || true
  fi
}
trap cleanup EXIT

run_user_space_setup() {
  if [[ $(id -un) == "$TARGET_USER" ]]; then
    install_zsh_config
    install_user_cli_tools
    if (( ! SKIP_RUNTIMES )); then
      install_runtimes
    fi
    configure_github_credentials
    return
  fi

  local group
  group=$(id -gn "$TARGET_USER")
  USER_STAGE=$(mktemp -d "${TMPDIR:-/tmp}/ci-up-user.XXXXXXXX")
  mkdir -p "$USER_STAGE/work"
  cp -R "$ROOT/lib" "$ROOT/config" "$USER_STAGE/"
  run_root chown -R "$TARGET_USER:$group" "$USER_STAGE"
  run_root chmod 700 "$USER_STAGE"

  printf 'Running user-space setup as %s (%s)...\n' "$TARGET_USER" "$TARGET_HOME"
  (
    cd /
    # shellcheck disable=SC2016
    run_as_user "$TARGET_USER" \
      env \
        HOME="$TARGET_HOME" \
        USER="$TARGET_USER" \
        LOGNAME="$TARGET_USER" \
        PATH='/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin' \
        ROOT="$USER_STAGE" \
        WORK="$USER_STAGE/work" \
        CI_NODE_VERSIONS="$CI_NODE_VERSIONS" \
        CI_NODE_DEFAULT="$CI_NODE_DEFAULT" \
        CI_PNPM_VERSION="$CI_PNPM_VERSION" \
        CI_BUN_VERSION="$CI_BUN_VERSION" \
        CI_PYTHON_VERSIONS="$CI_PYTHON_VERSIONS" \
        SKIP_RUNTIMES="$SKIP_RUNTIMES" \
        /bin/bash -euo pipefail -c '
          cd "$HOME"
          unset NVM_DIR ZDOTDIR XDG_CONFIG_HOME XDG_DATA_HOME XDG_CACHE_HOME
          warn() { printf "Warning: %s\n" "$*" >&2; }
          source "$ROOT/lib/system.sh"
          source "$ROOT/lib/shell.sh"
          source "$ROOT/lib/install.sh"
          install_zsh_config
          install_user_cli_tools
          if (( ! SKIP_RUNTIMES )); then
            install_runtimes
          fi
          configure_github_credentials
        '
  )
}

install_base_packages
install_playwright_deps
configure_sysctl_and_limits
configure_unattended_upgrades
ensure_target_user
configure_data_dirs "$DATA_DIR"
install_github_cli
install_tailscale

if [[ -n $HOSTNAME_TARGET ]]; then
  configure_hostname "$HOSTNAME_TARGET"
fi
if (( ! SKIP_FIREWALL )); then
  configure_firewall
fi
if (( HARDEN_SSH )); then
  harden_ssh
fi
if (( ! SKIP_DOCKER )); then
  install_docker
fi
if (( WITH_K3S )); then
  install_k3s_and_helm
fi

login_shell "$TARGET_USER"
run_user_space_setup
if (( ! SKIP_PRUNE_TIMER )); then
  install_prune_timer "$DATA_DIR"
fi

printf '\nci-up bootstrap complete (user: %s).\n' "$TARGET_USER"
printf 'Next steps:\n'
printf '  1. Connect Tailscale:  sudo tailscale up --ssh%s\n' "${HOSTNAME_TARGET:+ --hostname $HOSTNAME_TARGET}"
if [[ $(id -un) != "$TARGET_USER" ]]; then
  printf '  2. Switch to %s (or SSH in as %s@<host>):  su - %s\n' "$TARGET_USER" "$TARGET_USER" "$TARGET_USER"
  printf '  3. Verify the host:    ./bootstrap.sh --doctor --user %s\n' "$TARGET_USER"
else
  printf '  2. Open a new shell (or run "exec zsh") to pick up PATH, nvm, uv, and docker group membership.\n'
  printf '  3. Verify the host:    ./bootstrap.sh --doctor\n'
fi
if (( WITH_K3S )); then
  printf '  4. Deploy ARC runners: ./runners/setup-arc.sh --help\n'
else
  printf '  4. Optional: rerun with --with-k3s to add k3s + Helm for ephemeral ARC runners.\n'
fi
