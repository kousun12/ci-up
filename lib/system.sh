# Sourced by bootstrap.sh (Ubuntu 24.04+ Linux).
APT_UPDATED=0

run_root() {
  if (( EUID == 0 )); then
    "$@"
  else
    sudo "$@"
  fi
}

run_as_user() {
  local user=$1
  shift
  if [[ $(id -un) == "$user" ]]; then
    "$@"
  elif command -v runuser >/dev/null 2>&1; then
    run_root runuser -u "$user" -- "$@"
  else
    run_root sudo -H -u "$user" -- "$@"
  fi
}

valid_username() {
  local name=$1
  (( ${#name} >= 1 && ${#name} <= 32 )) &&
    [[ $name != root ]] &&
    [[ $name =~ ^[a-z_][a-z0-9_-]*$ ]]
}

user_home_dir() {
  local user=$1 home=
  if command -v getent >/dev/null 2>&1; then
    home=$(getent passwd "$user" 2>/dev/null | awk -F: 'NR==1 {print $6}')
  fi
  if [[ -z $home && $user == "$(id -un)" ]]; then
    home=$HOME
  fi
  printf '%s\n' "$home"
}

valid_hostname() {
  local name=$1
  (( ${#name} >= 1 && ${#name} <= 63 )) &&
    [[ $name =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?$ ]]
}

require_ubuntu() {
  if [[ $(uname -s) != Linux ]]; then
    printf 'ci-up only runs on Linux (Ubuntu 24.04 or newer).\n' >&2
    exit 1
  fi
  if [[ ! -r /etc/os-release ]]; then
    printf 'Cannot read /etc/os-release; ci-up requires Ubuntu 24.04 or newer.\n' >&2
    exit 1
  fi
  local id version_id major
  # shellcheck disable=SC1091
  id=$(source /etc/os-release && printf '%s' "${ID:-}")
  # shellcheck disable=SC1091
  version_id=$(source /etc/os-release && printf '%s' "${VERSION_ID:-}")
  major=${version_id%%.*}
  if [[ $id != ubuntu ]] || [[ ! $major =~ ^[0-9]+$ ]] || (( major < 24 )); then
    printf 'ci-up requires Ubuntu 24.04 or newer (detected: %s %s).\n' "${id:-unknown}" "${version_id:-unknown}" >&2
    exit 1
  fi
}

ubuntu_codename() {
  # shellcheck disable=SC1091
  source /etc/os-release && printf '%s' "${VERSION_CODENAME:-noble}"
}

apt_update_once() {
  if (( ! APT_UPDATED )); then
    run_root env DEBIAN_FRONTEND=noninteractive apt-get update -qq
    APT_UPDATED=1
  fi
}

apt_install() {
  apt_update_once
  run_root env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends "$@"
}

install_base_packages() {
  printf 'Installing base system packages and native CI libraries...\n'
  apt_install \
    apt-transport-https \
    btop \
    build-essential \
    ca-certificates \
    cmake \
    curl \
    dnsutils \
    fail2ban \
    ffmpeg \
    fontconfig \
    fonts-liberation \
    fonts-noto-color-emoji \
    fzf \
    git \
    git-lfs \
    gnupg \
    htop \
    iotop \
    jq \
    libbz2-dev \
    libcairo2-dev \
    libffi-dev \
    libgif-dev \
    libjpeg-dev \
    libmagic1 \
    libpango1.0-dev \
    libpq-dev \
    libreadline-dev \
    librsvg2-dev \
    libsqlite3-dev \
    libssl-dev \
    libxml2-dev \
    libxslt1-dev \
    locales \
    lsb-release \
    lsof \
    make \
    ncdu \
    neofetch \
    nvme-cli \
    openssh-server \
    pkg-config \
    postgresql-client \
    ripgrep \
    rsync \
    smartmontools \
    software-properties-common \
    sudo \
    sysstat \
    tar \
    tmux \
    ufw \
    unattended-upgrades \
    unzip \
    wget \
    xfsprogs \
    xz-utils \
    zip \
    zlib1g-dev \
    zsh \
    zsh-syntax-highlighting \
    zstd
  run_root git lfs install --system --skip-repo >/dev/null 2>&1 || true
  if ! locale -a 2>/dev/null | grep -Eiq '^en_US\.utf-?8$'; then
    run_root locale-gen en_US.UTF-8 >/dev/null 2>&1 || true
    run_root update-locale LANG=en_US.UTF-8 >/dev/null 2>&1 || true
  fi
}

install_playwright_deps() {
  printf 'Installing headless Chromium / Playwright system libraries...\n'
  local -a pkgs=(
    libdrm2
    libgbm1
    libnspr4
    libnss3
    libxcomposite1
    libxdamage1
    libxfixes3
    libxkbcommon0
    libxrandr2
    libxshmfence1
  )
  local pair primary fallback
  # Ubuntu 24.04 renamed several 64-bit time_t libraries with a t64 suffix.
  for pair in \
    'libasound2t64:libasound2' \
    'libatk1.0-0t64:libatk1.0-0' \
    'libatk-bridge2.0-0t64:libatk-bridge2.0-0' \
    'libatspi2.0-0t64:libatspi2.0-0' \
    'libcups2t64:libcups2'; do
    primary=${pair%%:*}
    fallback=${pair#*:}
    if apt-cache show "$primary" >/dev/null 2>&1; then
      pkgs+=("$primary")
    elif apt-cache show "$fallback" >/dev/null 2>&1; then
      pkgs+=("$fallback")
    fi
  done
  apt_install "${pkgs[@]}"
}

configure_sysctl_and_limits() {
  local sysctl_dst=/etc/sysctl.d/99-ci-up.conf
  local limits_dst=/etc/security/limits.d/99-ci-up-limits.conf
  if [[ ! -f $sysctl_dst ]] || ! cmp -s "$ROOT/config/99-ci-up.conf" "$sysctl_dst"; then
    printf 'Applying CI kernel sysctl tuning (%s)...\n' "$sysctl_dst"
    run_root install -m 644 "$ROOT/config/99-ci-up.conf" "$sysctl_dst"
    run_root sysctl --system >/dev/null
  else
    printf 'Keeping existing %s\n' "$sysctl_dst"
  fi
  if [[ ! -f $limits_dst ]] || ! cmp -s "$ROOT/config/99-ci-up-limits.conf" "$limits_dst"; then
    printf 'Applying CI file descriptor and process limits (%s)...\n' "$limits_dst"
    run_root install -m 644 "$ROOT/config/99-ci-up-limits.conf" "$limits_dst"
  else
    printf 'Keeping existing %s\n' "$limits_dst"
  fi
}

configure_unattended_upgrades() {
  local auto_cfg=/etc/apt/apt.conf.d/20auto-upgrades
  if [[ ! -f $auto_cfg ]] || ! grep -Fq 'Unattended-Upgrade "1"' "$auto_cfg"; then
    printf 'Enabling unattended security upgrades...\n'
    run_root tee "$auto_cfg" >/dev/null <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF
  fi
}

configure_data_dirs() {
  local base=$1 sub
  printf 'Ensuring CI cache and workspace directories under %s...\n' "$base"
  run_root mkdir -p "$base/work" "$base/cache"
  for sub in pnpm uv pip bun npm next playwright toolcache actions registry; do
    run_root mkdir -p "$base/cache/$sub"
    # World-writable with sticky bit so host users and container runner UIDs can share caches.
    run_root chmod 1777 "$base/cache/$sub"
  done
  run_root chmod 1777 "$base/work"
}

configure_firewall() {
  printf 'Configuring UFW firewall (allow OpenSSH and Tailscale, deny other inbound)...\n'
  run_root ufw default deny incoming >/dev/null
  run_root ufw default allow outgoing >/dev/null
  run_root ufw allow OpenSSH >/dev/null
  run_root ufw allow in on tailscale0 >/dev/null
  if (( WITH_K3S )); then
    # Allow k3s pod and service CIDRs to reach host-local cache services (e.g., registry mirror).
    run_root ufw allow in on cni0 >/dev/null
    run_root ufw allow in on flannel.1 >/dev/null
  fi
  run_root ufw --force enable >/dev/null
}

has_authorized_ssh_key() {
  local file=$1
  [[ -f $file && -r $file ]] &&
    grep -Eq '^[[:space:]]*(ssh-(ed25519|rsa|dss)|ecdsa-sha2-nistp(256|384|521)|sk-(ssh-ed25519|ecdsa-sha2-nistp256)@openssh\.com)[[:space:]]+' "$file"
}

root_has_authorized_ssh_key() {
  local file=$1
  if [[ -r $file ]]; then
    has_authorized_ssh_key "$file"
  elif run_root test -f "$file" 2>/dev/null; then
    run_root grep -Eq '^[[:space:]]*(ssh-(ed25519|rsa|dss)|ecdsa-sha2-nistp(256|384|521)|sk-(ssh-ed25519|ecdsa-sha2-nistp256)@openssh\.com)[[:space:]]+' "$file"
  else
    return 1
  fi
}

merge_authorized_keys() {
  local dst=$1 src line
  shift
  for src in "$@"; do
    [[ -f $src && -r $src ]] || continue
    while IFS= read -r line || [[ -n $line ]]; do
      if [[ $line =~ ^[[:space:]]*(ssh-(ed25519|rsa|dss)|ecdsa-sha2-nistp(256|384|521)|sk-(ssh-ed25519|ecdsa-sha2-nistp256)@openssh\.com)[[:space:]]+ ]]; then
        if [[ ! -f $dst ]] || ! grep -Fqx -- "$line" "$dst"; then
          printf '%s\n' "$line" >> "$dst"
        fi
      fi
    done < "$src"
  done
}

sync_user_authorized_keys() {
  local user=$1 group=$2 home=$3
  local dst=$home/.ssh/authorized_keys key_dir=$WORK/ssh-keys merged orig
  local -a sources=()
  mkdir -p "$key_dir"
  merged=$key_dir/merged
  orig=$key_dir/orig

  if run_root test -f "$dst" 2>/dev/null; then
    run_root cat "$dst" > "$orig"
    cp "$orig" "$merged"
  else
    : > "$orig"
    : > "$merged"
  fi

  if [[ $home != /root ]] && run_root test -f /root/.ssh/authorized_keys 2>/dev/null; then
    run_root cat /root/.ssh/authorized_keys > "$key_dir/root_keys"
    sources+=("$key_dir/root_keys")
  fi
  if [[ -n ${HOME:-} && $HOME != "$home" && $HOME != /root && -f $HOME/.ssh/authorized_keys && -r $HOME/.ssh/authorized_keys ]]; then
    cp "$HOME/.ssh/authorized_keys" "$key_dir/invoker_keys"
    sources+=("$key_dir/invoker_keys")
  fi

  if (( ${#sources[@]} > 0 )); then
    merge_authorized_keys "$merged" "${sources[@]}"
  fi

  if has_authorized_ssh_key "$merged" && { ! run_root test -f "$dst" 2>/dev/null || ! cmp -s "$orig" "$merged"; }; then
    printf 'Syncing SSH authorized_keys to %s...\n' "$dst"
    run_root install -d -m 700 -o "$user" -g "$group" "$home/.ssh"
    run_root install -m 600 -o "$user" -g "$group" "$merged" "$dst"
  fi
}

ensure_target_user() {
  local user=${TARGET_USER:-zo} group home sudoers_file tmp_sudoers
  valid_username "$user" || { warn "Invalid non-root user: $user"; return 1; }

  if ! id -u "$user" >/dev/null 2>&1; then
    printf 'Creating non-root user %s...\n' "$user"
    run_root useradd -m -s /bin/bash -G sudo "$user"
  else
    printf 'Using existing non-root user %s...\n' "$user"
    if getent group sudo >/dev/null 2>&1 && ! id -nG "$user" | grep -qw sudo; then
      printf 'Adding %s to the sudo group...\n' "$user"
      run_root usermod -aG sudo "$user"
    fi
  fi

  home=$(user_home_dir "$user")
  if [[ -z $home ]]; then
    warn "Could not resolve home directory for user $user."
    return 1
  fi
  TARGET_HOME=$home
  group=$(id -gn "$user")

  if [[ ! -d $home ]]; then
    run_root mkdir -p "$home"
    run_root chown "$user:$group" "$home"
  fi

  sudoers_file=/etc/sudoers.d/90-ci-up-$user
  if ! run_root test -f "$sudoers_file" 2>/dev/null || ! run_root grep -Fqx -- "$user ALL=(ALL) NOPASSWD:ALL" "$sudoers_file" 2>/dev/null; then
    tmp_sudoers=$(mktemp "$WORK/sudoers.XXXXXX")
    printf '# Managed by ci-up: passwordless sudo for %s.\n%s ALL=(ALL) NOPASSWD:ALL\n' "$user" "$user" > "$tmp_sudoers"
    chmod 440 "$tmp_sudoers"
    if command -v visudo >/dev/null 2>&1 && ! run_root visudo -cf "$tmp_sudoers" >/dev/null 2>&1; then
      warn "Generated sudoers drop-in failed visudo check; skipping $sudoers_file."
    else
      run_root install -d -m 755 /etc/sudoers.d
      run_root install -m 440 "$tmp_sudoers" "$sudoers_file"
    fi
  fi

  sync_user_authorized_keys "$user" "$group" "$home"

  if command -v loginctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
    run_root loginctl enable-linger "$user" >/dev/null 2>&1 || true
  fi
}

harden_ssh() {
  local target_keyfile=${TARGET_HOME:-$HOME}/.ssh/authorized_keys
  local keyfile=$HOME/.ssh/authorized_keys
  local dropin=/etc/ssh/sshd_config.d/99-ci-up-hardening.conf
  if ! root_has_authorized_ssh_key "$target_keyfile" &&
     ! root_has_authorized_ssh_key "$keyfile" &&
     ! root_has_authorized_ssh_key /root/.ssh/authorized_keys; then
    warn "Refusing to disable SSH password auth: no valid public key found in $target_keyfile or /root/.ssh/authorized_keys."
    return 1
  fi
  printf 'Hardening SSH configuration (%s)...\n' "$dropin"
  run_root mkdir -p /etc/ssh/sshd_config.d
  run_root tee "$dropin" >/dev/null <<'EOF'
# Managed by ci-up: require key-based SSH authentication.
PasswordAuthentication no
KbdInteractiveAuthentication no
ChallengeResponseAuthentication no
PermitRootLogin prohibit-password
PubkeyAuthentication yes
EOF
  # Ubuntu 24.04 uses ssh.socket activation, so /run/sshd may not exist yet for sshd -t.
  run_root install -d -m 755 /run/sshd
  if ! run_root sshd -t; then
    run_root rm -f "$dropin"
    warn 'sshd config validation failed; reverted SSH hardening drop-in.'
    return 1
  fi
  run_root systemctl reload ssh 2>/dev/null || run_root systemctl reload sshd 2>/dev/null || true
}

configure_hostname() {
  local name=$1
  valid_hostname "$name" || { warn "Invalid hostname: $name"; return 1; }
  printf 'Setting system hostname to %s...\n' "$name"
  run_root hostnamectl set-hostname "$name"
  if grep -Eq '^127\.0\.1\.1[[:space:]]+' /etc/hosts; then
    run_root sed -i -E "s|^127\.0\.1\.1[[:space:]].*|127.0.1.1 $name|" /etc/hosts
  else
    printf '127.0.1.1 %s\n' "$name" | run_root tee -a /etc/hosts >/dev/null
  fi
  if command -v tailscale >/dev/null 2>&1 && tailscale status >/dev/null 2>&1; then
    if ! run_root tailscale set --hostname "$name"; then
      warn "Could not update Tailscale hostname; run: sudo tailscale set --hostname $name"
    fi
  fi
}

install_prune_timer() {
  local data_dir=$1
  local prune_bin=/usr/local/sbin/ci-up-prune
  local health_bin=/usr/local/sbin/ci-up-health
  local svc=/etc/systemd/system/ci-up-prune.service
  local timer=/etc/systemd/system/ci-up-prune.timer
  local health_svc=/etc/systemd/system/ci-up-health.service
  local health_timer=/etc/systemd/system/ci-up-health.timer

  printf 'Installing cache-pruning and health-check timers (%s)...\n' "$data_dir"
  run_root install -m 755 "$ROOT/runners/prune-caches.sh" "$prune_bin"
  run_root install -m 755 "$ROOT/runners/check-health.sh" "$health_bin"

  run_root tee "$svc" >/dev/null <<EOF
[Unit]
Description=Prune ci-up NVMe caches and stale container layers
After=network-online.target docker.service

[Service]
Type=oneshot
ExecStart=${prune_bin} --data-dir ${data_dir}
EOF

  run_root tee "$timer" >/dev/null <<'EOF'
[Unit]
Description=Run ci-up weekly cache pruning

[Timer]
OnCalendar=Sun *-*-* 04:00:00
RandomizedDelaySec=15m
Persistent=true

[Install]
WantedBy=timers.target
EOF

  run_root tee "$health_svc" >/dev/null <<EOF
[Unit]
Description=Check ci-up disk and CI service health
After=network-online.target

[Service]
Type=oneshot
StateDirectory=ci-up
ExecStart=${health_bin} --data-dir ${data_dir} --state-file /var/lib/ci-up/health.state
EOF

  run_root tee "$health_timer" >/dev/null <<'EOF'
[Unit]
Description=Run ci-up disk and service health check every 15 minutes

[Timer]
OnCalendar=*:0/15
RandomizedDelaySec=60
Persistent=false

[Install]
WantedBy=timers.target
EOF

  if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
    run_root systemctl daemon-reload
    run_root systemctl enable --now ci-up-prune.timer >/dev/null
    run_root systemctl enable --now ci-up-health.timer >/dev/null
  fi
}
