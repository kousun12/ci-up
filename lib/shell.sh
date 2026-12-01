# Sourced by bootstrap.sh (interactive shell setup matching mac-up).
ZSH_LOADER='[[ ! -r "$HOME/.config/ci-up/zshrc.zsh" ]] || source "$HOME/.config/ci-up/zshrc.zsh"'

read_login_shell() {
  local user=${1:-$(id -un)}
  if command -v getent >/dev/null 2>&1; then
    getent passwd "$user" | awk -F: '{print $7}'
  else
    printf '%s\n' "${SHELL:-}"
  fi
}

login_shell() {
  local user=${1:-${TARGET_USER:-$(id -un)}} zsh_path current
  zsh_path=$(command -v zsh || true)
  if [[ -z $zsh_path ]]; then
    warn 'zsh is not installed; skipping login shell change.'
    return
  fi
  current=$(read_login_shell "$user")
  if [[ $current != "$zsh_path" ]]; then
    printf 'Setting login shell for %s to %s...\n' "$user" "$zsh_path"
    run_root chsh -s "$zsh_path" "$user" || warn "Could not change login shell for $user to $zsh_path."
  fi
}

install_zsh_config() {
  local zdotdir=${ZDOTDIR:-$HOME} rc managed aliases=$HOME/.bash_aliases
  rc=$zdotdir/.zshrc
  managed=$HOME/.config/ci-up/zshrc.zsh
  mkdir -p "$zdotdir" "${managed%/*}"
  if [[ ! -e $aliases && ! -L $aliases ]]; then
    cp "$ROOT/config/bash_aliases" "$aliases"
  fi
  if [[ ! -e $managed ]] || ! cmp -s "$ROOT/config/zshrc.zsh" "$managed"; then
    install -m 644 "$ROOT/config/zshrc.zsh" "$managed"
  fi
  if [[ -f $rc ]] && grep -Fqx -- "$ZSH_LOADER" "$rc"; then
    return
  fi
  if [[ -e $rc || -L $rc ]]; then
    [[ -f $rc ]] || { warn "Not a regular file: $rc"; return 1; }
    local backup
    backup=$(mktemp "$rc.ci-up-backup.XXXXXX")
    cp -p "$rc" "$backup"
    printf 'Backed up zsh config to %s\n' "$backup"
  fi
  printf '\n# ci-up\n%s\n' "$ZSH_LOADER" >> "$rc"
}

configure_github_credentials() {
  local gh
  gh=$(command -v gh || true)
  if [[ -z $gh ]]; then
    return
  fi
  if "$gh" auth status --hostname github.com >/dev/null 2>&1; then
    "$gh" auth setup-git --hostname github.com
    printf 'GitHub CLI is configured as Git HTTPS credential helper for GitHub.\n'
  else
    printf '%s\n' 'To enable GitHub HTTPS credentials, sign in and configure the helper:' \
      '  gh auth login --hostname github.com --git-protocol https' \
      '  gh auth setup-git --hostname github.com'
  fi
}
