# shell/wezterm-ollama.zsh
# Zero-fork Zsh integration for wezterm-ollama (safe for <60ms shell startup).
#
# Usage in ~/.zshrc:
#   source /path/to/wezterm-ollama/shell/wezterm-ollama.zsh
#
# Optional ZLE keybindings (after sourcing):
#   bindkey '\eo' wezterm-ollama-pick-widget   # Alt+o: pick model
#   bindkey '^Xo' wezterm-ollama-chat-widget   # Ctrl+X o: quick chat (avoids SS3 \eO prefix)

# Resolve bundled CLI path using pure Zsh expansion (zero subprocess forks).
if [[ -z "${_WEZTERM_OLLAMA_CLI:-}" ]]; then
  typeset -g _WEZTERM_OLLAMA_CLI="${${(%):-%x}:A:h:h}/bin/wezterm-ollama"
fi

_wezterm_ollama_exec() {
  if [[ -x "$_WEZTERM_OLLAMA_CLI" ]]; then
    "$_WEZTERM_OLLAMA_CLI" "$@"
  else
    command wezterm-ollama "$@"
  fi
}

ollama-pick() {
  _wezterm_ollama_exec pick "$@"
}

ollama-chat() {
  _wezterm_ollama_exec chat "$@"
}

ollama-status() {
  _wezterm_ollama_exec status "$@"
}

ollama-models() {
  _wezterm_ollama_exec models "$@"
}

ollama-sessions() {
  _wezterm_ollama_exec sessions "$@"
}

# Optional ZLE widgets (registered lazily only in interactive shells; no keys bound by default).
if [[ -o interactive ]]; then
  wezterm-ollama-pick-widget() {
    zle -I
    _wezterm_ollama_exec pick < /dev/tty
    zle reset-prompt
  }
  zle -N wezterm-ollama-pick-widget

  wezterm-ollama-chat-widget() {
    zle -I
    _wezterm_ollama_exec chat < /dev/tty
    zle reset-prompt
  }
  zle -N wezterm-ollama-chat-widget
fi
