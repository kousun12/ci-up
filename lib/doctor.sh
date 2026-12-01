# Read-only diagnostics for ci-up. Never modifies host state or runs network calls.
doctor_ok() { printf 'OK    %s\n' "$*"; }
doctor_info() { printf 'INFO  %s\n' "$*"; }
doctor_issue() {
  printf 'CHECK %s\n' "$*"
  DOCTOR_ISSUES=$((DOCTOR_ISSUES + 1))
}

doctor_cmd() {
  local label=$1 cmd=$2 path
  if path=$(command -v "$cmd" 2>/dev/null); then
    doctor_ok "$label: $path"
  else
    doctor_issue "$label: '$cmd' not found on PATH"
  fi
}

doctor_file() {
  local label=$1 path=$2 mode=$3
  if { [[ $mode == executable && -f $path && -x $path ]] ||
       [[ $mode == readable && -f $path && -r $path ]] ||
       [[ $mode == directory && -d $path ]]; }; then
    doctor_ok "$label: $path"
  else
    doctor_issue "$label: expected $path"
  fi
}

doctor_os() {
  local os arch pretty mem_gb cores
  os=$(uname -s)
  arch=$(uname -m)
  if [[ $os != Linux ]]; then
    doctor_issue "OS: $os ($arch) — ci-up targets Ubuntu 24.04+ Linux"
    return
  fi
  if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
    pretty=$(source /etc/os-release && printf '%s' "${PRETTY_NAME:-Linux}")
    doctor_ok "OS: $pretty ($arch)"
  else
    doctor_issue 'OS: /etc/os-release missing'
  fi
  cores=$(nproc 2>/dev/null || printf '?')
  mem_gb=$(awk '/^MemTotal:/ {printf "%.0f", $2/1048576}' /proc/meminfo 2>/dev/null || printf '?')
  doctor_info "Hardware: ${cores} logical CPUs, ${mem_gb} GiB RAM"
}

doctor_user() {
  local user=${TARGET_USER:-$(id -un)}
  if ! id -u "$user" >/dev/null 2>&1; then
    doctor_issue "User: '$user' does not exist"
    TARGET_HOME=
    return
  fi
  if [[ $user == "$(id -un)" ]]; then
    TARGET_HOME=$HOME
  else
    TARGET_HOME=$(user_home_dir "$user")
  fi
  doctor_ok "User: $user (home ${TARGET_HOME:-unknown})"
  if [[ $(uname -s) == Linux ]]; then
    if command -v getent >/dev/null 2>&1 && getent group sudo >/dev/null 2>&1; then
      if id -nG "$user" | grep -qw sudo; then
        doctor_ok "Sudo group: $user is in sudo"
      else
        doctor_issue "Sudo group: $user is not in sudo"
      fi
    fi
    if command -v docker >/dev/null 2>&1 && command -v getent >/dev/null 2>&1 && getent group docker >/dev/null 2>&1; then
      if id -nG "$user" | grep -qw docker; then
        doctor_ok "Docker group: $user is in docker"
      else
        doctor_issue "Docker group: $user is not in docker"
      fi
    fi
  fi
}

doctor_shell() {
  local user=${TARGET_USER:-$(id -un)} home=${TARGET_HOME:-} zsh_path current zdotdir rc managed
  if [[ -z $home ]]; then
    doctor_issue "Login shell: cannot check (user '$user' home unavailable)"
    doctor_issue "Managed zsh config: cannot check (user '$user' home unavailable)"
    return
  fi
  if [[ $user == "$(id -un)" ]]; then
    zdotdir=${ZDOTDIR:-$home}
  else
    zdotdir=$home
  fi
  rc=$zdotdir/.zshrc
  managed=$home/.config/ci-up/zshrc.zsh
  zsh_path=$(command -v zsh 2>/dev/null || true)
  current=$(read_login_shell "$user" 2>/dev/null || true)
  if [[ -n $zsh_path && $current == "$zsh_path" ]]; then
    doctor_ok "Login shell ($user): $current"
  else
    doctor_issue "Login shell ($user): ${current:-unknown} (expected ${zsh_path:-/usr/bin/zsh})"
  fi
  if [[ -f $rc ]] && grep -Fqx -- "$ZSH_LOADER" "$rc" &&
     cmp -s "$ROOT/config/zshrc.zsh" "$managed"; then
    doctor_ok 'Managed zsh config: loader and config match ci-up'
  else
    doctor_issue 'Managed zsh config: loader or config missing or different'
  fi
}

doctor_tools_and_runtimes() {
  local user=${TARGET_USER:-$(id -un)} home=${TARGET_HOME:-} bin nvm_dir tool
  if [[ -n $home ]]; then
    bin=$home/.local/bin
    if [[ $user == "$(id -un)" ]]; then
      nvm_dir=${NVM_DIR:-$home/.nvm}
      export PATH="$bin:$home/.bun/bin:$PATH"
    else
      nvm_dir=$home/.nvm
      export PATH="$bin:$home/.bun/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
    fi
  else
    bin=/nonexistent
    nvm_dir=/nonexistent
  fi
  for tool in git gh rg jq fzf tmux btop neofetch psql; do
    doctor_cmd "$tool" "$tool"
  done
  doctor_file nvm "$nvm_dir/nvm.sh" readable
  doctor_file fx "$bin/fx" executable
  doctor_file k9s "$bin/k9s" executable
  doctor_file uv "$bin/uv" executable
  doctor_file uvx "$bin/uvx" executable
  doctor_cmd node node
  doctor_cmd pnpm pnpm
  doctor_cmd bun bun
  if [[ -f /etc/ld.so.cache ]] && command -v ldconfig >/dev/null 2>&1; then
    if ldconfig -p 2>/dev/null | grep -Fq 'libmagic.so.1'; then
      doctor_ok 'Native library: libmagic.so.1 present'
    else
      doctor_issue 'Native library: libmagic.so.1 missing (install libmagic1)'
    fi
  fi
}

doctor_system_tuning() {
  doctor_file 'CI sysctl drop-in' /etc/sysctl.d/99-ci-up.conf readable
  doctor_file 'CI limits drop-in' /etc/security/limits.d/99-ci-up-limits.conf readable
  if [[ -r /proc/sys/fs/inotify/max_user_watches ]]; then
    local watches
    watches=$(< /proc/sys/fs/inotify/max_user_watches)
    if (( watches >= 524288 )); then
      doctor_ok "inotify max_user_watches: $watches"
    else
      doctor_issue "inotify max_user_watches: $watches (expected >= 524288)"
    fi
  fi
}

doctor_services() {
  doctor_cmd docker docker
  if command -v docker >/dev/null 2>&1; then
    if [[ -S /var/run/docker.sock ]]; then
      doctor_ok 'Docker socket: /var/run/docker.sock present'
    else
      doctor_issue 'Docker socket: /var/run/docker.sock not found'
    fi
    doctor_file 'Docker daemon config' /etc/docker/daemon.json readable
  fi

  doctor_cmd tailscale tailscale
  if command -v systemctl >/dev/null 2>&1; then
    if systemctl is-active --quiet tailscaled 2>/dev/null; then
      doctor_ok 'tailscaled service: active'
    else
      doctor_issue 'tailscaled service: inactive'
    fi
  fi

  if command -v k3s >/dev/null 2>&1; then
    doctor_ok "k3s: $(command -v k3s)"
    if command -v systemctl >/dev/null 2>&1; then
      if systemctl is-active --quiet k3s 2>/dev/null; then
        doctor_ok 'k3s server service: active'
        doctor_cmd helm helm
      elif systemctl is-active --quiet k3s-agent 2>/dev/null; then
        doctor_ok 'k3s-agent worker service: active'
      else
        doctor_issue 'k3s service: neither k3s nor k3s-agent is active'
      fi
    else
      doctor_cmd helm helm
    fi
  else
    doctor_info 'k3s: not installed (optional; rerun bootstrap.sh with --with-k3s for ARC)'
  fi

  if [[ -x /usr/local/sbin/ci-up-prune ]]; then
    doctor_ok 'Cache prune script: /usr/local/sbin/ci-up-prune'
    if command -v systemctl >/dev/null 2>&1; then
      if systemctl is-enabled --quiet ci-up-prune.timer 2>/dev/null; then
        doctor_ok 'Weekly prune timer: ci-up-prune.timer enabled'
      else
        doctor_issue 'Weekly prune timer: ci-up-prune.timer not enabled'
      fi
    fi
  else
    doctor_info 'Cache prune script: /usr/local/sbin/ci-up-prune not installed'
  fi

  if [[ -x /usr/local/sbin/ci-up-health ]]; then
    doctor_ok 'Health check script: /usr/local/sbin/ci-up-health'
    if command -v systemctl >/dev/null 2>&1; then
      if systemctl is-enabled --quiet ci-up-health.timer 2>/dev/null; then
        doctor_ok 'Health check timer: ci-up-health.timer enabled'
      else
        doctor_issue 'Health check timer: ci-up-health.timer not enabled'
      fi
    fi
    if [[ -r /etc/ci-up/alerts.env ]]; then
      doctor_ok 'Health alert webhook config: /etc/ci-up/alerts.env present'
    else
      doctor_info 'Health alert webhook config: /etc/ci-up/alerts.env not configured (optional)'
    fi
  else
    doctor_info 'Health check script: /usr/local/sbin/ci-up-health not installed'
  fi
}

doctor_storage() {
  local sub avail
  doctor_file "CI data dir ($DATA_DIR)" "$DATA_DIR" directory
  for sub in pnpm uv next playwright toolcache; do
    doctor_file "CI cache ($sub)" "$DATA_DIR/cache/$sub" directory
  done
  if [[ -d $DATA_DIR ]]; then
    avail=$(df -h "$DATA_DIR" 2>/dev/null | awk 'NR==2 {print $4 " free on " $1 " (" $5 " used)"}')
    [[ -n $avail ]] && doctor_info "Storage ($DATA_DIR): $avail"
  fi
}

run_doctor() {
  local DOCTOR_ISSUES=0
  printf 'ci-up doctor (local read-only checks)\n\n'
  doctor_os
  doctor_user
  doctor_shell
  doctor_tools_and_runtimes
  doctor_system_tuning
  doctor_services
  doctor_storage
  printf '\n%d item(s) to review. No changes made.\n' "$DOCTOR_ISSUES"
  (( DOCTOR_ISSUES == 0 ))
}
