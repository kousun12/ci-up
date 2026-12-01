# Sourced by bootstrap.sh (APT vendor repos, Docker, Tailscale, runtimes, and k3s).

download() {
  curl -q --proto '=https' --proto-redir '=https' --fail --silent --show-error \
    --location --retry 2 --connect-timeout 15 --max-time 600 -o "$2" "$1"
}

install_archive() (
  local url=$1 name=$2 dest=$3 entry=$4 stage
  if [[ -r $dest/$entry ]]; then
    printf 'Keeping existing %s\n' "$dest"
    return
  fi
  [[ ! -e $dest && ! -L $dest ]] || { warn "Refusing to overwrite $dest"; return 1; }
  mkdir -p "${dest%/*}"
  stage=$(mktemp -d "${dest%/*}/.ci-up.XXXXXXXX")
  trap 'rm -rf -- "$stage"' EXIT
  download "$url" "$stage/release.tar.gz"
  tar -xzf "$stage/release.tar.gz" -C "$stage"
  [[ -r $stage/$name/$entry ]] || { warn "Missing $entry in $url"; return 1; }
  mv -n "$stage/$name" "$dest"
  [[ ! -e $stage/$name ]] || { warn "Destination appeared during install: $dest"; return 1; }
)

verify_sha256() {
  local expected=$1 file=$2 actual
  if command -v sha256sum >/dev/null 2>&1; then
    actual=$(sha256sum "$file" | awk '{print $1}')
  else
    actual=$(shasum -a 256 "$file" | awk '{print $1}')
  fi
  [[ $actual == "$expected" ]]
}

install_release_binary() (
  local dest=$1 url=$2 sha256=$3 archive_entry=${4:-} stage source
  if [[ -f $dest && -x $dest ]]; then
    printf 'Keeping existing %s\n' "$dest"
    return
  fi
  [[ ! -e $dest && ! -L $dest ]] || { warn "Refusing to overwrite $dest"; return 1; }
  mkdir -p "${dest%/*}"
  stage=$(mktemp -d "${dest%/*}/.ci-up.XXXXXXXX")
  trap 'rm -rf -- "$stage"' EXIT
  printf 'Installing %s...\n' "${dest##*/}"
  source=$stage/download
  download "$url" "$source"
  if ! verify_sha256 "$sha256" "$source"; then
    warn "Checksum verification failed for $url"
    return 1
  fi
  if [[ -n $archive_entry ]]; then
    tar -xzf "$source" -C "$stage" "$archive_entry"
    source=$stage/$archive_entry
  fi
  install -m 755 "$source" "$stage/executable"
  mv -n "$stage/executable" "$dest"
  [[ ! -e $stage/executable ]] || { warn "Destination appeared during install: $dest"; return 1; }
)

install_k9s() {
  local bin=$HOME/.local/bin version=0.51.0 target sha
  case $(uname -m) in
    x86_64|amd64)
      target=amd64
      sha=c3752ad51a5a4015a113819c4eeb6e55a4d0e4b8e652494797532f6fc8161dd7
      ;;
    aarch64|arm64)
      target=arm64
      sha=3ee05c82e5f9198928a4e86133608ba6a2c10a2244d6a7789e820f78319d640c
      ;;
    *)
      warn 'No k9s binary configured for this architecture'
      return 1
      ;;
  esac
  install_release_binary "$bin/k9s" \
    "https://github.com/derailed/k9s/releases/download/v$version/k9s_Linux_$target.tar.gz" \
    "$sha" \
    k9s
}

install_github_cli() {
  if command -v gh >/dev/null 2>&1; then
    printf 'Keeping existing gh (%s)\n' "$(gh --version | head -n 1)"
    return
  fi
  printf 'Installing GitHub CLI (gh)...\n'
  local keyring=/etc/apt/keyrings/githubcli-archive-keyring.gpg
  local arch
  arch=$(dpkg --print-architecture)
  run_root mkdir -p /etc/apt/keyrings
  download https://cli.github.com/packages/githubcli-archive-keyring.gpg "$WORK/gh.gpg"
  run_root install -m 644 "$WORK/gh.gpg" "$keyring"
  printf 'deb [arch=%s signed-by=%s] https://cli.github.com/packages stable main\n' "$arch" "$keyring" |
    run_root tee /etc/apt/sources.list.d/github-cli.list >/dev/null
  APT_UPDATED=0
  apt_install gh
}

install_tailscale() {
  if command -v tailscale >/dev/null 2>&1; then
    printf 'Keeping existing Tailscale (%s)\n' "$(tailscale version | head -n 1)"
    return
  fi
  printf 'Installing Tailscale...\n'
  local codename keyring=/usr/share/keyrings/tailscale-archive-keyring.gpg
  codename=$(ubuntu_codename)
  download "https://pkgs.tailscale.com/stable/ubuntu/$codename.noarmor.gpg" "$WORK/tailscale.gpg"
  run_root install -m 644 "$WORK/tailscale.gpg" "$keyring"
  download "https://pkgs.tailscale.com/stable/ubuntu/$codename.tailscale-keyring.list" "$WORK/tailscale.list"
  run_root install -m 644 "$WORK/tailscale.list" /etc/apt/sources.list.d/tailscale.list
  APT_UPDATED=0
  apt_install tailscale
  run_root systemctl enable --now tailscaled >/dev/null 2>&1 || true
}

install_docker() {
  if ! command -v docker >/dev/null 2>&1; then
    printf 'Installing Docker Engine, Buildx, and Compose...\n'
    local codename arch keyring=/etc/apt/keyrings/docker.asc
    codename=$(ubuntu_codename)
    arch=$(dpkg --print-architecture)
    run_root mkdir -p /etc/apt/keyrings
    download https://download.docker.com/linux/ubuntu/gpg "$WORK/docker.asc"
    run_root install -m 644 "$WORK/docker.asc" "$keyring"
    printf 'deb [arch=%s signed-by=%s] https://download.docker.com/linux/ubuntu %s stable\n' \
      "$arch" "$keyring" "$codename" |
      run_root tee /etc/apt/sources.list.d/docker.list >/dev/null
    APT_UPDATED=0
    apt_install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
  else
    printf 'Keeping existing Docker (%s)\n' "$(docker --version)"
  fi

  local daemon_dst=/etc/docker/daemon.json backup
  run_root mkdir -p /etc/docker
  if [[ ! -f $daemon_dst ]]; then
    run_root install -m 644 "$ROOT/config/docker-daemon.json" "$daemon_dst"
    run_root systemctl enable --now docker >/dev/null 2>&1 || true
    run_root systemctl restart docker
  elif ! cmp -s "$ROOT/config/docker-daemon.json" "$daemon_dst"; then
    backup=$(mktemp "$WORK/docker-daemon.backup.XXXXXX")
    run_root cp -p "$daemon_dst" "$backup"
    warn "Existing $daemon_dst differs from ci-up default; keeping existing config unchanged."
  fi

  local docker_user=${TARGET_USER:-$(id -un)}
  if [[ $docker_user != root ]] && id -u "$docker_user" >/dev/null 2>&1 && ! id -nG "$docker_user" | grep -qw docker; then
    printf 'Adding %s to the docker group...\n' "$docker_user"
    run_root usermod -aG docker "$docker_user"
  fi
  run_root systemctl enable --now docker >/dev/null 2>&1 || true
}

install_user_cli_tools() {
  local bin=$HOME/.local/bin highlight_version=0.8.0
  mkdir -p "$bin"
  export PATH="$bin:$PATH"

  install_archive \
    "https://codeload.github.com/zsh-users/zsh-syntax-highlighting/tar.gz/refs/tags/$highlight_version" \
    "zsh-syntax-highlighting-$highlight_version" \
    "$HOME/.local/share/zsh/plugins/zsh-syntax-highlighting" \
    zsh-syntax-highlighting.zsh

  if [[ ! -x $bin/uv || ! -x $bin/uvx ]]; then
    printf 'Installing uv and uvx...\n'
    download https://astral.sh/uv/install.sh "$WORK/uv.sh"
    UV_INSTALL_DIR="$bin" UV_NO_MODIFY_PATH=1 /bin/sh "$WORK/uv.sh"
  else
    printf 'Keeping existing uv (%s)\n' "$("$bin/uv" --version)"
  fi

  if [[ ! -x $bin/fx ]]; then
    printf 'Installing fx...\n'
    download https://fx.sh/setup.sh "$WORK/fx.sh"
    FX_INSTALL_DIR="$bin" /bin/bash "$WORK/fx.sh"
  else
    printf 'Keeping existing fx (%s)\n' "$("$bin/fx" --version)"
  fi

  install_k9s
}

install_runtimes() {
  local nvm_version=0.41.0 nvm_dir=${NVM_DIR:-$HOME/.nvm} bin=$HOME/.local/bin
  local node_ver py_ver node_bin tool
  mkdir -p "$bin"

  install_archive \
    "https://codeload.github.com/nvm-sh/nvm/tar.gz/refs/tags/v$nvm_version" \
    "nvm-$nvm_version" \
    "$nvm_dir" \
    nvm.sh

  printf 'Installing Node versions (%s; default %s) and pnpm@%s...\n' \
    "$CI_NODE_VERSIONS" "$CI_NODE_DEFAULT" "$CI_PNPM_VERSION"
  # Run nvm in a subshell because nvm.sh is not nounset-clean.
  (
    set +u
    export NVM_DIR=$nvm_dir
    # shellcheck source=/dev/null
    source "$nvm_dir/nvm.sh"
    for node_ver in $CI_NODE_VERSIONS; do
      nvm install "$node_ver"
    done
    nvm alias default "$CI_NODE_DEFAULT"
    nvm use "$CI_NODE_DEFAULT"
    # Install pnpm via npm directly because Node 26+ no longer bundles Corepack.
    if ! command -v pnpm >/dev/null 2>&1 || [[ $(pnpm --version) != "$CI_PNPM_VERSION" ]]; then
      npm install -g "pnpm@$CI_PNPM_VERSION"
    fi
  )

  # Expose the default Node/pnpm shims on ~/.local/bin for non-interactive shells.
  node_bin=$(
    set +u
    export NVM_DIR=$nvm_dir
    # shellcheck source=/dev/null
    source "$nvm_dir/nvm.sh" --no-use
    nvm which default 2>/dev/null || true
  )
  if [[ -n $node_bin && -x $node_bin ]]; then
    node_bin=${node_bin%/*}
    for tool in node npm npx pnpm; do
      if [[ -x $node_bin/$tool ]]; then
        ln -sf "$node_bin/$tool" "$bin/$tool"
      fi
    done
  fi

  if [[ ! -x $HOME/.bun/bin/bun ]]; then
    printf 'Installing Bun %s...\n' "$CI_BUN_VERSION"
    download https://bun.sh/install "$WORK/bun-install.sh"
    BUN_INSTALL="$HOME/.bun" /bin/bash "$WORK/bun-install.sh" "bun-v$CI_BUN_VERSION"
  else
    printf 'Keeping existing Bun (%s)\n' "$("$HOME/.bun/bin/bun" --version)"
  fi
  if [[ -x $HOME/.bun/bin/bun ]]; then
    ln -sf "$HOME/.bun/bin/bun" "$bin/bun"
    [[ -x $HOME/.bun/bin/bunx ]] && ln -sf "$HOME/.bun/bin/bunx" "$bin/bunx"
  fi

  if [[ -x $bin/uv ]]; then
    printf 'Installing Python runtimes (%s) via uv...\n' "$CI_PYTHON_VERSIONS"
    for py_ver in $CI_PYTHON_VERSIONS; do
      "$bin/uv" python install "$py_ver"
    done
  fi
}

install_k3s_and_helm() {
  local ts_ip=
  if command -v tailscale >/dev/null 2>&1; then
    ts_ip=$(tailscale ip -4 2>/dev/null | head -n 1 || true)
  fi

  if ! command -v k3s >/dev/null 2>&1; then
    printf 'Installing k3s server (without Traefik)...\n'
    run_root mkdir -p /etc/rancher/k3s
    {
      printf 'disable:\n  - traefik\n'
      printf 'write-kubeconfig-mode: "0644"\n'
      if [[ -n $ts_ip ]]; then
        # Bind k3s and Flannel to tailscale0 so worker nodes can join over Tailscale
        # without opening public firewall ports.
        printf 'node-ip: %s\n' "$ts_ip"
        printf 'flannel-iface: tailscale0\n'
        printf 'tls-san:\n  - %s\n' "$ts_ip"
      fi
    } | run_root tee /etc/rancher/k3s/config.yaml >/dev/null
    download https://get.k3s.io "$WORK/k3s-install.sh"
    run_root env INSTALL_K3S_EXEC='server' /bin/sh "$WORK/k3s-install.sh"
    if [[ -z $ts_ip ]]; then
      printf 'Tip: Tailscale was not signed in yet; before joining worker nodes over Tailscale,\n'
      printf '     add node-ip / flannel-iface: tailscale0 / tls-san to /etc/rancher/k3s/config.yaml and restart k3s.\n'
    fi
  else
    printf 'Keeping existing k3s (%s)\n' "$(k3s --version | head -n 1)"
  fi

  if [[ -r /etc/rancher/k3s/k3s.yaml ]]; then
    local kube_user=${TARGET_USER:-$(id -un)} kube_home=${TARGET_HOME:-$HOME} kube_group
    if [[ $kube_user != "$(id -un)" ]] && id -u "$kube_user" >/dev/null 2>&1; then
      kube_group=$(id -gn "$kube_user")
      run_root install -d -m 700 -o "$kube_user" -g "$kube_group" "$kube_home/.kube"
      if ! run_root test -e "$kube_home/.kube/config"; then
        run_root install -m 600 -o "$kube_user" -g "$kube_group" /etc/rancher/k3s/k3s.yaml "$kube_home/.kube/config"
      fi
    else
      mkdir -p "$kube_home/.kube"
      if [[ ! -e $kube_home/.kube/config ]]; then
        cp /etc/rancher/k3s/k3s.yaml "$kube_home/.kube/config"
        chmod 600 "$kube_home/.kube/config"
      fi
    fi
  fi

  if ! command -v helm >/dev/null 2>&1; then
    printf 'Installing Helm 3...\n'
    download https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 "$WORK/get-helm-3.sh"
    run_root /bin/bash "$WORK/get-helm-3.sh"
  else
    printf 'Keeping existing helm (%s)\n' "$(helm version --short)"
  fi
}
