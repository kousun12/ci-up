# ci-up interactive shell settings for Linux hosts.
typeset -U path
path=("$HOME/.local/bin" "$HOME/.bun/bin" "${path[@]}")
export PATH

if [[ -f "$HOME/.bash_aliases" && -r "$HOME/.bash_aliases" ]]; then
  source "$HOME/.bash_aliases"
fi

HISTFILE=${ZDOTDIR:-$HOME}/.zsh_history
HISTSIZE=300000
SAVEHIST=250000
setopt INC_APPEND_HISTORY HIST_IGNORE_DUPS HIST_FIND_NO_DUPS
bindkey -M emacs '^R' history-incremental-search-backward
bindkey -M viins '^R' history-incremental-search-backward

# Load only fzf's key bindings so it leaves existing Tab completion alone.
if [[ -t 0 && -o zle ]] && (( $+commands[fzf] )); then
  : ${FZF_CTRL_R_OPTS='--layout=reverse --border --prompt="History> "'}
  if _ci_up_fzf=$(command fzf --zsh 2>/dev/null); then
    FZF_CTRL_T_COMMAND='' FZF_ALT_C_COMMAND='' source <(
      printf '%s\n' "$_ci_up_fzf" | sed -n '/^### key-bindings\.zsh ###$/,/^### end: key-bindings\.zsh ###$/p'
    )
  elif [[ -r /usr/share/doc/fzf/examples/key-bindings.zsh ]]; then
    FZF_CTRL_T_COMMAND='' FZF_ALT_C_COMMAND='' source /usr/share/doc/fzf/examples/key-bindings.zsh
  fi
  unset _ci_up_fzf
fi

PROMPT='%B%F{green}%m%f:%F{cyan}%~%f%b%1(V. %F{yellow}%1v%f.) '
if (( $+commands[git] )); then
  autoload -Uz add-zsh-hook vcs_info
  zstyle ':vcs_info:*' enable git
  zstyle ':vcs_info:git:*' formats '(%b)'
  zstyle ':vcs_info:git:*' actionformats '(%b|%a)'
  _zsh_prompt_git() {
    vcs_info
    psvar[1]=$vcs_info_msg_0_
  }
  add-zsh-hook precmd _zsh_prompt_git
fi

export NVM_DIR=${NVM_DIR:-$HOME/.nvm}
if (( ! $+functions[nvm] )) && [[ -r "$NVM_DIR/nvm.sh" ]]; then
  source "$NVM_DIR/nvm.sh"
fi

# Source highlighting after setting up bindings and widgets.
for _ci_up_highlighter in \
  "$HOME/.local/share/zsh/plugins/zsh-syntax-highlighting/zsh-syntax-highlighting.zsh" \
  /usr/share/zsh-syntax-highlighting/zsh-syntax-highlighting.zsh; do
  if (( ! $+functions[_zsh_highlight] )) && [[ -r "$_ci_up_highlighter" ]]; then
    source "$_ci_up_highlighter"
    break
  fi
done
unset _ci_up_highlighter
