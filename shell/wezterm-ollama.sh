# shell/wezterm-ollama.sh
# POSIX/Bash shell integration for wezterm-ollama (zero subprocess forks at source time).
#
# Usage in ~/.bashrc or ~/.profile:
#   . /path/to/wezterm-ollama/shell/wezterm-ollama.sh

_wezterm_ollama_exec() {
  if [ -n "${WEZTERM_OLLAMA_CLI:-}" ] && [ -x "$WEZTERM_OLLAMA_CLI" ]; then
    "$WEZTERM_OLLAMA_CLI" "$@"
  else
    wezterm-ollama "$@"
  fi
}

ollama_pick() {
  _wezterm_ollama_exec pick "$@"
}

ollama_chat() {
  _wezterm_ollama_exec chat "$@"
}

ollama_status() {
  _wezterm_ollama_exec status "$@"
}

ollama_models() {
  _wezterm_ollama_exec models "$@"
}

ollama_sessions() {
  _wezterm_ollama_exec sessions "$@"
}

# Hyphenated convenience aliases (POSIX-compatible, matching Zsh function names)
alias ollama-pick='ollama_pick'
alias ollama-chat='ollama_chat'
alias ollama-status='ollama_status'
alias ollama-models='ollama_models'
alias ollama-sessions='ollama_sessions'
