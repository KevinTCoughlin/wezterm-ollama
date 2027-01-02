#!/usr/bin/env bash
# Unit & integration tests for bin/wezterm-ollama and shell integrations.
# Runs cleanly under macOS Bash 3.2+ and Linux Bash.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CLI="$REPO_ROOT/bin/wezterm-ollama"

TMPDIR_TEST="$(mktemp -d)"
trap 'rm -rf "$TMPDIR_TEST"' EXIT

MOCK_BIN="$TMPDIR_TEST/mock-bin"
STATE_DIR="$TMPDIR_TEST/state"
CACHE_HOME="$TMPDIR_TEST/cache"
SESSIONS_DIR="$TMPDIR_TEST/sessions"
mkdir -p "$MOCK_BIN" "$STATE_DIR" "$CACHE_HOME" "$SESSIONS_DIR"

PASS=0
FAIL=0

assert_eq() {
  local actual="$1"
  local expected="$2"
  local msg="$3"
  if [[ "$actual" != "$expected" ]]; then
    printf 'FAIL: %s\n  expected: [%s]\n  actual:   [%s]\n' "$msg" "$expected" "$actual" >&2
    FAIL=$((FAIL + 1))
    exit 1
  fi
  PASS=$((PASS + 1))
}

assert_contains() {
  local haystack="$1"
  local needle="$2"
  local msg="$3"
  if [[ "$haystack" != *"$needle"* ]]; then
    printf 'FAIL: %s\n  expected substring: [%s]\n  actual:             [%s]\n' "$msg" "$needle" "$haystack" >&2
    FAIL=$((FAIL + 1))
    exit 1
  fi
  PASS=$((PASS + 1))
}

assert_exit() {
  local actual="$1"
  local expected="$2"
  local msg="$3"
  if [[ "$actual" -ne "$expected" ]]; then
    printf 'FAIL: %s (expected exit %d, got %d)\n' "$msg" "$expected" "$actual" >&2
    FAIL=$((FAIL + 1))
    exit 1
  fi
  PASS=$((PASS + 1))
}

# Create mock executables
cat > "$MOCK_BIN/curl" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$MOCK_STATE_DIR/curl.calls"
url="${@: -1}"
case "$url" in
  */api/ps)
    if [[ -f "$MOCK_STATE_DIR/ps.fail" ]]; then
      echo "curl: (7) Failed to connect" >&2
      exit 7
    fi
    cat "$MOCK_STATE_DIR/ps.json"
    ;;
  */api/tags)
    if [[ -f "$MOCK_STATE_DIR/tags.fail" ]]; then
      echo "curl: (7) Failed to connect" >&2
      exit 7
    fi
    cat "$MOCK_STATE_DIR/tags.json"
    ;;
  *)
    echo "unexpected url: $url" >&2
    exit 22
    ;;
esac
EOF

cat > "$MOCK_BIN/osascript" <<'EOF'
#!/usr/bin/env bash
{
  printf 'ARGS:'
  for a in "$@"; do
    printf ' [%s]' "$a"
  done
  printf '\nSCRIPT:\n'
  cat
  printf '\n---END---\n'
} > "$MOCK_STATE_DIR/osascript.last"
EOF

cat > "$MOCK_BIN/fzf" <<'EOF'
#!/usr/bin/env bash
input="$(cat)"
printf '%s\n' "$input" > "$MOCK_STATE_DIR/fzf.input"
if [[ -f "$MOCK_STATE_DIR/fzf.cancel" ]]; then
  exit 130
fi
pick_line="${MOCK_FZF_LINE:-1}"
printf '%s\n' "$input" | sed -n "${pick_line}p"
EOF

cat > "$MOCK_BIN/ollama" <<'EOF'
#!/usr/bin/env bash
printf 'MODEL=%s HOST=%s ARGS=%s\n' "${OLLAMA_MODEL:-}" "${OLLAMA_HOST:-}" "$*" > "$MOCK_STATE_DIR/ollama.last"
EOF

cat > "$MOCK_BIN/wezterm" <<'EOF'
#!/usr/bin/env bash
printf 'ARGS=%s\n' "$*" > "$MOCK_STATE_DIR/wezterm.last"
EOF

cat > "$MOCK_BIN/ghostty" <<'EOF'
#!/usr/bin/env bash
printf 'MODEL=%s HOST=%s ARGS=%s\n' "${OLLAMA_MODEL:-}" "${OLLAMA_HOST:-}" "$*" > "$MOCK_STATE_DIR/ghostty.last"
EOF

chmod +x "$MOCK_BIN"/*

# Helper to invoke CLI with clean test environment
run_cli() {
  MOCK_STATE_DIR="$STATE_DIR" \
  XDG_CACHE_HOME="$CACHE_HOME" \
  WEZTERM_OLLAMA_PATH="$MOCK_BIN/ollama" \
  PATH="$MOCK_BIN:$PATH" \
  "$CLI" "$@"
}

reset_state() {
  rm -rf "${STATE_DIR:?}"/* "${CACHE_HOME:?}"/*
}

# ---------------------------------------------------------------------------
# 1. Version, help, and host validation
# ---------------------------------------------------------------------------
out="$(run_cli --version)"
assert_eq "$out" "wezterm-ollama 1.0.0" "--version output"

out="$(run_cli help)"
assert_contains "$out" "wezterm-ollama" "help mentions tool name"
assert_contains "$out" "status" "help mentions status subcommand"

set +e
err="$(OLLAMA_HOST="file:///etc/passwd" run_cli status 2>&1)"
rc=$?
set -e
assert_exit "$rc" 1 "file:// host rejected"
assert_contains "$err" "http:// or https://" "file:// host error actionable"

for bad_host in "http://" "https:///" "http://bad host:11434"; do
  set +e
  err="$(OLLAMA_HOST="$bad_host" run_cli status 2>&1)"
  rc=$?
  set -e
  assert_exit "$rc" 1 "invalid host rejected: $bad_host"
done

set +e
err="$(WEZTERM_OLLAMA_CACHE_TTL="abc" run_cli status 2>&1)"
rc=$?
set -e
assert_exit "$rc" 1 "non-numeric TTL rejected"

# Overflowing TTL values must be rejected instead of wrapping around 64-bit bash arithmetic
for bad_ttl in "9223372036854775808" "18446744073709551615" "18446744073709551626" "99999999999999999999999"; do
  set +e
  err="$(WEZTERM_OLLAMA_CACHE_TTL="$bad_ttl" run_cli status 2>&1)"
  rc=$?
  set -e
  assert_exit "$rc" 1 "overflowing TTL rejected: $bad_ttl"
  assert_contains "$err" "within 64-bit range" "overflowing TTL error message: $bad_ttl"
done

# Zero-padded valid TTL values remain accepted
out="$(WEZTERM_OLLAMA_CACHE_TTL="000000000000000000000000" run_cli status --format plain 2>&1)"
assert_contains "$out" "🦙" "zero-padded zero TTL accepted"

set +e
err="$(run_cli unknown-cmd 2>&1)"
rc=$?
set -e
assert_exit "$rc" 1 "unknown command exits 1"

# ---------------------------------------------------------------------------
# 2. Status formats (running, idle, stopped) & display_name registry port
# ---------------------------------------------------------------------------
reset_state
cat > "$STATE_DIR/ps.json" <<'EOF'
{"models":[{"name":"llama3.2:latest"},{"name":"gemma:2b"}]}
EOF

out="$(OLLAMA_HOST="http://127.0.0.1:11434/" run_cli status --format starship)"
assert_eq "$out" "🦙 llama3.2" "starship running output"

# Second call should hit cache without calling curl again
curl_count="$(wc -l < "$STATE_DIR/curl.calls" | tr -d ' ')"
assert_eq "$curl_count" "1" "first status call invoked curl once"

out="$(OLLAMA_HOST="http://127.0.0.1:11434" run_cli status --format plain)"
assert_eq "$out" "🦙 ● llama3.2" "plain running output from cache"
curl_count="$(wc -l < "$STATE_DIR/curl.calls" | tr -d ' ')"
assert_eq "$curl_count" "1" "normalized host reused cache without extra curl"
out="$(WEZTERM_OLLAMA_CACHE_TTL=08 OLLAMA_HOST="127.0.0.1:11434" run_cli status --format plain 2>&1)"
assert_eq "$out" "🦙 ● llama3.2" "zero-padded TTL uses decimal seconds"


out="$(OLLAMA_HOST="127.0.0.1:11434" run_cli status --format ansi)"
assert_contains "$out" "llama3.2" "ansi output contains model"
assert_contains "$out" $'\033[' "ansi output contains ANSI escape"
curl_count="$(wc -l < "$STATE_DIR/curl.calls" | tr -d ' ')"
assert_eq "$curl_count" "1" "bare host:port normalized to same cache key"

out="$(run_cli status --format json)"
assert_eq "$out" '{"status":"running","model":"llama3.2:latest","display_model":"llama3.2","models":["llama3.2:latest","gemma:2b"],"host":"http://127.0.0.1:11434"}' "json running output"

# --refresh bypasses cache
out="$(run_cli status --format starship --refresh)"
assert_eq "$out" "🦙 llama3.2" "refresh still outputs running model"
curl_count="$(wc -l < "$STATE_DIR/curl.calls" | tr -d ' ')"
assert_eq "$curl_count" "2" "--refresh bypassed cache"

# Overflowing cache timestamps must miss cache instead of wrapping around 64-bit bash arithmetic
if command -v python3 >/dev/null 2>&1; then
  cat > "$STATE_DIR/tags.json" <<'EOF'
{"models":[{"name":"fresh:1","size":1024,"details":{"parameter_size":"1B"}}]}
EOF
  now_ts="$(date +%s)"
  wrap_ts="$(python3 -c 'import sys; print((1 << 64) + int(sys.argv[1]) - 1)' "$now_ts")"
  mkdir -p "$CACHE_HOME/wezterm-ollama"
  printf '%s\nrunning\nstale:1\n' "$wrap_ts" > "$CACHE_HOME/wezterm-ollama/status-http_c__s__s_127.0.0.1_c_11434.cache"
  printf '%s\nstale:1\t1B\t100\n' "$wrap_ts" > "$CACHE_HOME/wezterm-ollama/models-http_c__s__s_127.0.0.1_c_11434.cache"
  out="$(run_cli status --format plain)"
  assert_eq "$out" "🦙 ● llama3.2" "overflowing status cache timestamp does not serve stale data"
  out="$(run_cli models)"
  assert_eq "$out" "fresh:1" "overflowing models cache timestamp does not serve stale data"
fi

# Host isolation: different host misses cache
cat > "$STATE_DIR/ps.json" <<'EOF'
{"models":[{"name":"localhost:5000/library/llama3:latest"}]}
EOF
out="$(OLLAMA_HOST="http://127.0.0.2:11434" run_cli status --format starship)"
assert_eq "$out" "🦙 localhost:5000/library/llama3" "registry port preserved when stripping tag"

cat > "$STATE_DIR/ps.json" <<'EOF'
{"models":[{"name":"localhost:5000/library/llama3"}]}
EOF
out="$(OLLAMA_HOST="http://127.0.0.2:11434" WEZTERM_OLLAMA_CACHE_TTL=0 run_cli status --format starship)"
assert_eq "$out" "🦙 localhost:5000/library/llama3" "registry port preserved without tag"

cat > "$STATE_DIR/ps.json" <<'EOF'
{"models":[{"name":"hf.co/user/repo-GGUF:Q4_K_M"}]}
EOF
out="$(OLLAMA_HOST="http://127.0.0.2:11434" WEZTERM_OLLAMA_CACHE_TTL=0 run_cli status --format starship)"
assert_eq "$out" "🦙 hf.co/user/repo-GGUF" "hf.co repo tag stripped cleanly"

# Idle server
cat > "$STATE_DIR/ps.json" <<'EOF'
{"models":[]}
EOF
out="$(WEZTERM_OLLAMA_CACHE_TTL=0 run_cli status --format starship)"
assert_eq "$out" "" "starship prints nothing when idle"

out="$(WEZTERM_OLLAMA_CACHE_TTL=0 run_cli status --format starship --show-idle)"
assert_eq "$out" "🦙 idle" "starship --show-idle prints idle"

out="$(WEZTERM_OLLAMA_CACHE_TTL=0 run_cli status --format plain)"
assert_eq "$out" "🦙 ● idle" "plain idle output"

out="$(WEZTERM_OLLAMA_CACHE_TTL=0 run_cli status --format json)"
assert_eq "$out" '{"status":"running","model":null,"display_model":null,"models":[],"host":"http://127.0.0.1:11434"}' "json idle output"

# Stopped server
touch "$STATE_DIR/ps.fail"
out="$(WEZTERM_OLLAMA_CACHE_TTL=0 run_cli status --format starship)"
assert_eq "$out" "" "starship prints nothing when stopped"

out="$(WEZTERM_OLLAMA_CACHE_TTL=0 run_cli status --format starship --show-offline)"
assert_eq "$out" "🦙 off" "starship --show-offline prints off"

out="$(WEZTERM_OLLAMA_CACHE_TTL=0 run_cli status --format plain)"
assert_eq "$out" "🦙 ○ off" "plain stopped output"

out="$(WEZTERM_OLLAMA_CACHE_TTL=0 run_cli status --format json)"
assert_eq "$out" '{"status":"stopped","model":null,"display_model":null,"models":[],"host":"http://127.0.0.1:11434"}' "json stopped output"
rm -f "$STATE_DIR/ps.fail"

# ---------------------------------------------------------------------------
# 3. JSON parser backends (jq, python3, pure POSIX awk) + malformed JSON
# ---------------------------------------------------------------------------
reset_state
cat > "$STATE_DIR/tags.json" <<'EOF'
{
  "models": [
    {"name": "llama3.2:latest", "size": 2147483648, "details": {"parameter_size": "3B"}},
    {"model": "gemma:2b", "size": 1073741824, "details": {}},
    {"name": "llama3.2:latest", "size": 2147483648, "details": {"parameter_size": "3B"}}
  ]
}
EOF
cat > "$STATE_DIR/ps.json" <<'EOF'
{"models":[{"name":"llama3.2:latest"},{"model":"gemma:2b"},{"name":"llama3.2:latest"}]}
EOF

for backend in jq python3 awk; do
  if [[ "$backend" != "awk" ]] && ! command -v "$backend" >/dev/null 2>&1; then
    continue
  fi
  out="$(WEZTERM_OLLAMA_JSON_PARSER="$backend" WEZTERM_OLLAMA_CACHE_TTL=0 run_cli models)"
  assert_eq "$out" $'llama3.2:latest\ngemma:2b' "models parsed & deduped via $backend"

  out="$(WEZTERM_OLLAMA_JSON_PARSER="$backend" WEZTERM_OLLAMA_CACHE_TTL=0 run_cli models --json)"
  assert_eq "$out" '[{"name":"llama3.2:latest","params":"3B","size":2147483648},{"name":"gemma:2b","params":"","size":1073741824}]' "models --json via $backend"

  out="$(WEZTERM_OLLAMA_JSON_PARSER="$backend" WEZTERM_OLLAMA_CACHE_TTL=0 run_cli models --running)"
  assert_eq "$out" $'llama3.2:latest\ngemma:2b' "models --running via $backend"
done

# Malformed & wrong-shape JSON treated as unavailable
for bad_json in '{"message":"wrong shape"}' 'not-json' ''; do
  printf '%s' "$bad_json" > "$STATE_DIR/ps.json"
  for backend in jq python3 awk; do
    if [[ "$backend" != "awk" ]] && ! command -v "$backend" >/dev/null 2>&1; then
      continue
    fi
    out="$(WEZTERM_OLLAMA_JSON_PARSER="$backend" WEZTERM_OLLAMA_CACHE_TTL=0 run_cli status --format plain)"
    assert_eq "$out" "🦙 ○ off" "bad JSON ($backend) treated as stopped"
  done
done

# Hostile server responses: flag-like names, control/escape sequences, C1/bidi controls, and tab injection
cat > "$STATE_DIR/tags.json" <<'EOF'
{
  "models": [
    {"name": "--insecure", "size": 1024, "details": {"parameter_size": "1B"}},
    {"name": "", "model": "-h", "size": 1024, "details": {"parameter_size": "1B"}},
    {"name": "\u001b]52;c;cHduZWQ=\u0007evil:latest", "size": 1024, "details": {"parameter_size": "3B"}},
    {"name": "llama\u001b[2J:latest", "size": 1024, "details": {"parameter_size": "3B"}},
    {"name": "qwen\u009b31m:8b", "size": 1024, "details": {"parameter_size": "8B"}},
    {"name": "gemma\u202e:2b", "size": 1024, "details": {"parameter_size": "2B"}},
    {"name": "tab\tname:1b", "size": 1024, "details": {"parameter_size": "1B"}},
    {"name": "phi3:mini", "size": 1073741824, "details": {"parameter_size": "3B\t0,\"injected\":true"}},
    {"name": "mistral:7b", "size": 2147483648, "details": {"parameter_size": "\u001b[31m7B"}}
  ]
}
EOF
cat > "$STATE_DIR/ps.json" <<'EOF'
{
  "models": [
    {"name": "--verbose"},
    {"name": "\u001b]52;c;cHduZWQ=\u0007evil:latest"},
    {"name": "qwen\u009b31m:8b"},
    {"name": "gemma\u202e:2b"},
    {"name": "phi3:mini"}
  ]
}
EOF
for backend in jq python3 awk; do
  if [[ "$backend" != "awk" ]] && ! command -v "$backend" >/dev/null 2>&1; then
    continue
  fi
  out="$(WEZTERM_OLLAMA_JSON_PARSER="$backend" WEZTERM_OLLAMA_CACHE_TTL=0 run_cli models)"
  assert_eq "$out" $'phi3:mini\nmistral:7b' "hostile/flag model names dropped via $backend"

  out="$(WEZTERM_OLLAMA_JSON_PARSER="$backend" WEZTERM_OLLAMA_CACHE_TTL=0 run_cli models --json)"
  assert_eq "$out" '[{"name":"phi3:mini","params":"","size":1073741824},{"name":"mistral:7b","params":"","size":2147483648}]' "unsafe parameter_size cleared without JSON injection via $backend"

  out="$(WEZTERM_OLLAMA_JSON_PARSER="$backend" WEZTERM_OLLAMA_CACHE_TTL=0 run_cli models --running)"
  assert_eq "$out" "phi3:mini" "hostile/flag running models dropped via $backend"

  out="$(WEZTERM_OLLAMA_JSON_PARSER="$backend" WEZTERM_OLLAMA_CACHE_TTL=0 run_cli status --format starship)"
  assert_eq "$out" "🦙 phi3" "status ignores hostile running models via $backend"
done

# Nested "models"/"name"/"size" keys, quoted "models" strings, and escaped leading-dash names
cat > "$STATE_DIR/ps.json" <<'EOF'
{"note":"\"models\":[{\"name\":\"in-string\"}]","meta":{"models":[{"name":"nested"}]},"models":[{"name":"\u002d-flag"},{"name":"right\u003alatest"}]}
EOF
cat > "$STATE_DIR/tags.json" <<'EOF'
{"meta":{"models":[{"name":"nested"}]},"models":[{"details":{"name":"wrong","size":999,"meta":{"parameter_size":"99B"},"parameter_size":"7B"},"name":"\u002d-flag","size":123},{"details":{"name":"wrong","size":999,"meta":{"parameter_size":"99B"},"parameter_size":"7B"},"name":"right\u003alatest","size":1234}]}
EOF
for backend in jq python3 awk; do
  if [[ "$backend" != "awk" ]] && ! command -v "$backend" >/dev/null 2>&1; then
    continue
  fi
  out="$(WEZTERM_OLLAMA_JSON_PARSER="$backend" WEZTERM_OLLAMA_CACHE_TTL=0 run_cli models --running)"
  assert_eq "$out" "right:latest" "nested models and escaped dash names handled via $backend"

  out="$(WEZTERM_OLLAMA_JSON_PARSER="$backend" WEZTERM_OLLAMA_CACHE_TTL=0 run_cli models --json)"
  assert_eq "$out" '[{"name":"right:latest","params":"7B","size":1234}]' "nested details/name/size and escaped ASCII handled via $backend"
done

# Leading-dash and control-char model names rejected before launching ollama
for bad_model in "--insecure" "-h" $'bad\033[31mmodel' $'bad\tmodel' $'bad\nmodel' $'bad\033]52;c;cHduZWQ=\007\nmodel'; do
  set +e
  err="$(run_cli chat --target inplace -- "$bad_model" 2>&1)"
  rc=$?
  set -e
  assert_exit "$rc" 1 "unsafe/flag chat model rejected"
  assert_contains "$err" "invalid model name" "unsafe/flag chat model error message"
done

# A successful empty model list is a cache hit until expiry or --refresh.
reset_state
printf '%s\n' '{"models":[]}' > "$STATE_DIR/tags.json"
out="$(WEZTERM_OLLAMA_CACHE_TTL=600 run_cli models --json)"
assert_eq "$out" '[]' "models returns an empty inventory"
printf '%s\n' '{"models":[{"name":"fresh:1"}]}' > "$STATE_DIR/tags.json"
out="$(WEZTERM_OLLAMA_CACHE_TTL=600 run_cli models --json)"
assert_eq "$out" '[]' "models reuses the cached empty inventory"
curl_count="$(wc -l < "$STATE_DIR/curl.calls" | tr -d ' ')"
assert_eq "$curl_count" "1" "empty inventory cache hit does not invoke curl"
out="$(WEZTERM_OLLAMA_CACHE_TTL=600 run_cli models --refresh)"
assert_eq "$out" "fresh:1" "models --refresh bypasses the cached empty inventory"

# ---------------------------------------------------------------------------
# 4. pick (--print, fzf, select fallback, cancel)
# ---------------------------------------------------------------------------
reset_state
cat > "$STATE_DIR/tags.json" <<'EOF'
{"models":[
  {"name":"llama3.2:latest","size":2147483648,"details":{"parameter_size":"3B"}},
  {"name":"qwen2.5:7b","size":5368709120,"details":{"parameter_size":"7B"}}
]}
EOF

out="$(MOCK_FZF_LINE=2 run_cli pick --print)"
assert_eq "$out" "qwen2.5:7b" "pick --print selects second model via fzf"
fzf_in="$(cat "$STATE_DIR/fzf.input")"
assert_contains "$fzf_in" $'llama3.2:latest\tllama3.2:latest (3B, 2.0GB)' "fzf label includes params & size"
assert_contains "$fzf_in" $'qwen2.5:7b\tqwen2.5:7b (7B, 5.0GB)' "fzf label includes second model details"

# fzf cancel exits 0 with empty output
touch "$STATE_DIR/fzf.cancel"
out="$(run_cli pick --print)"
assert_eq "$out" "" "pick cancel exits cleanly with empty output"
rm -f "$STATE_DIR/fzf.cancel"

# select fallback without fzf
out="$(printf '2\n' | WEZTERM_OLLAMA_NO_FZF=1 run_cli pick --print 2>/dev/null)"
assert_eq "$out" "qwen2.5:7b" "pick --print works with select fallback"

# ---------------------------------------------------------------------------
# 5. Launch targets: Ghostty 1.4.0 AppleScript, splits, Linux Ghostty, WezTerm, inplace
# ---------------------------------------------------------------------------
reset_state
cat > "$STATE_DIR/tags.json" <<'EOF'
{"models":[{"name":"llama3.2:latest","size":2147483648,"details":{"parameter_size":"3B"}}]}
EOF

# Ghostty macOS auto -> ghostty-tab via AppleScript
TERM_PROGRAM="ghostty" WEZTERM_OLLAMA_OS="Darwin" run_cli pick
osa="$(cat "$STATE_DIR/osascript.last")"
assert_contains "$osa" "new tab in front window with configuration cfg" "macOS Ghostty auto opens new tab"
assert_contains "$osa" "set cfg to new surface configuration" "uses Ghostty surface configuration"
assert_contains "$osa" "OLLAMA_MODEL=llama3.2:latest" "passes OLLAMA_MODEL env var"
assert_contains "$osa" "OLLAMA_HOST=http://127.0.0.1:11434" "passes OLLAMA_HOST env var"
assert_contains "$osa" "'$MOCK_BIN/ollama' 'run' 'llama3.2:latest'" "shell-quotes ollama run command"

# Shell-quoting & AppleScript safety with tricky characters (quotes, $, spaces)
# shellcheck disable=SC2016
tricky_model='odd "model" '\''name'\'' $(whoami)'
TERM_PROGRAM="ghostty" WEZTERM_OLLAMA_OS="Darwin" run_cli chat "$tricky_model"
osa="$(cat "$STATE_DIR/osascript.last")"
assert_contains "$osa" "on run argv" "uses argv passing for AppleScript injection safety"
assert_contains "$osa" "OLLAMA_MODEL=$tricky_model" "passes tricky model in env argv safely"
assert_contains "$osa" "'\''name'\''" "properly escapes single quotes in shell command"
# Verify the quoted command string executes safely under /bin/sh -c without command substitution
cmd_arg="$(sed -n '1s/^ARGS: \[-\] \[\(.*\)\] \[.*\] \[OLLAMA_MODEL=.*$/\1/p' "$STATE_DIR/osascript.last")"
MOCK_STATE_DIR="$STATE_DIR" /bin/sh -c "$cmd_arg"
assert_eq "$(cat "$STATE_DIR/ollama.last")" "MODEL= HOST= ARGS=run $tricky_model" "quoted Ghostty command executes safely under /bin/sh -c"

# Ghostty macOS split-right & split-down
WEZTERM_OLLAMA_OS="Darwin" run_cli chat "llama3.2:latest" --target ghostty-split-right
osa="$(cat "$STATE_DIR/osascript.last")"
assert_contains "$osa" "split term direction right with configuration cfg" "ghostty-split-right AppleScript"

WEZTERM_OLLAMA_OS="Darwin" run_cli chat "llama3.2:latest" --target ghostty-split-down
osa="$(cat "$STATE_DIR/osascript.last")"
assert_contains "$osa" "split term direction down with configuration cfg" "ghostty-split-down AppleScript"

# Ghostty Linux auto -> ghostty +new-tab
TERM_PROGRAM="ghostty" WEZTERM_OLLAMA_OS="Linux" run_cli chat "llama3.2:latest"
gh="$(cat "$STATE_DIR/ghostty.last")"
assert_contains "$gh" "ARGS=+new-tab -e $MOCK_BIN/ollama run llama3.2:latest" "Linux Ghostty uses +new-tab -e"
assert_contains "$gh" "MODEL=llama3.2:latest" "Linux Ghostty exports OLLAMA_MODEL"

# WezTerm auto -> wezterm cli spawn
TERM_PROGRAM="WezTerm" GHOSTTY_RESOURCES_DIR="" run_cli chat "llama3.2:latest"
wt="$(cat "$STATE_DIR/wezterm.last")"
assert_contains "$wt" "cli spawn --cwd" "WezTerm auto uses wezterm cli spawn"
assert_contains "$wt" "OLLAMA_MODEL=llama3.2:latest" "WezTerm passes OLLAMA_MODEL"

# inplace target
run_cli chat "llama3.2:latest" --target inplace
ol="$(cat "$STATE_DIR/ollama.last")"
assert_contains "$ol" "MODEL=llama3.2:latest" "inplace sets OLLAMA_MODEL"
assert_contains "$ol" "ARGS=run llama3.2:latest" "inplace runs ollama run"

# ---------------------------------------------------------------------------
# 6. chat model priority: arg -> OLLAMA_MODEL -> running -> first available
# ---------------------------------------------------------------------------
reset_state
cat > "$STATE_DIR/ps.json" <<'EOF'
{"models":[{"name":"running-model:latest"}]}
EOF
cat > "$STATE_DIR/tags.json" <<'EOF'
{"models":[{"name":"first-tag:latest"}]}
EOF

OLLAMA_MODEL="env-model:1b" run_cli chat "arg-model:2b" --target inplace
assert_contains "$(cat "$STATE_DIR/ollama.last")" "ARGS=run arg-model:2b" "chat prefers positional arg"

OLLAMA_MODEL="env-model:1b" run_cli chat --target inplace
assert_contains "$(cat "$STATE_DIR/ollama.last")" "ARGS=run env-model:1b" "chat falls back to OLLAMA_MODEL"

OLLAMA_MODEL="" run_cli chat --target inplace
assert_contains "$(cat "$STATE_DIR/ollama.last")" "ARGS=run running-model:latest" "chat falls back to running model"

cat > "$STATE_DIR/ps.json" <<'EOF'
{"models":[]}
EOF
OLLAMA_MODEL="" WEZTERM_OLLAMA_CACHE_TTL=0 run_cli chat --target inplace
assert_contains "$(cat "$STATE_DIR/ollama.last")" "ARGS=run first-tag:latest" "chat falls back to first available tag"

# ---------------------------------------------------------------------------
# 7. sessions subcommand
# ---------------------------------------------------------------------------
reset_state
rm -rf "${SESSIONS_DIR:?}"/*
touch "$SESSIONS_DIR/llama3.2_2026-01-01.json"
touch "$SESSIONS_DIR/qwen2.5_2026-01-05.json"

out="$(WEZTERM_OLLAMA_SESSIONS_DIR="$SESSIONS_DIR" MOCK_FZF_LINE=1 run_cli sessions --print)"
assert_eq "$out" "qwen2.5" "sessions picks reverse-sorted session and extracts model prefix"

# Launching session inplace
WEZTERM_OLLAMA_SESSIONS_DIR="$SESSIONS_DIR" MOCK_FZF_LINE=2 run_cli sessions --target inplace
assert_contains "$(cat "$STATE_DIR/ollama.last")" "ARGS=run llama3.2" "sessions launches resolved model"

# Tilde expansion in WEZTERM_OLLAMA_SESSIONS_DIR
mkdir -p "$TMPDIR_TEST/fakehome/.ollama/sessions"
touch "$TMPDIR_TEST/fakehome/.ollama/sessions/mistral_2026-02-01.json"
# shellcheck disable=SC2088
out="$(HOME="$TMPDIR_TEST/fakehome" WEZTERM_OLLAMA_SESSIONS_DIR="~/.ollama/sessions" MOCK_FZF_LINE=1 run_cli sessions --print)"
assert_eq "$out" "mistral" "sessions expands ~ in WEZTERM_OLLAMA_SESSIONS_DIR"

# Missing sessions dir errors cleanly
set +e
err="$(WEZTERM_OLLAMA_SESSIONS_DIR="$TMPDIR_TEST/does-not-exist" run_cli sessions 2>&1)"
rc=$?
set -e
assert_exit "$rc" 1 "missing sessions dir exits 1"
assert_contains "$err" "no saved sessions found" "missing sessions dir error message"

# Leading dash in sessions dir rejected
set +e
err="$(WEZTERM_OLLAMA_SESSIONS_DIR="-bad" run_cli sessions 2>&1)"
rc=$?
set -e
assert_exit "$rc" 1 "leading dash sessions dir rejected"

# Real helpers/chat.py session files (<timestamp>-<hex>.json) read model from JSON
reset_state
rm -rf "${SESSIONS_DIR:?}"/*
cat > "$SESSIONS_DIR/20261121T150000Z-a1b2c3d4.json" <<'EOF'
{"format":"wezterm-ollama-session","version":1,"model":"llama3.2:latest","messages":[{"role":"user","content":"hi"}]}
EOF
for backend in jq python3 awk; do
  if [[ "$backend" != "awk" ]] && ! command -v "$backend" >/dev/null 2>&1; then
    continue
  fi
  out="$(WEZTERM_OLLAMA_JSON_PARSER="$backend" WEZTERM_OLLAMA_SESSIONS_DIR="$SESSIONS_DIR" MOCK_FZF_LINE=1 run_cli sessions --print)"
  assert_eq "$out" "llama3.2:latest" "sessions reads model from JSON session file via $backend"
done

# An object inside a root array has no top-level session model.
rm -rf "${SESSIONS_DIR:?}"/*
echo '[{"model":"nested"}]' > "$SESSIONS_DIR/fallback_2026-01-05.json"
out="$(WEZTERM_OLLAMA_JSON_PARSER=awk WEZTERM_OLLAMA_SESSIONS_DIR="$SESSIONS_DIR" MOCK_FZF_LINE=1 run_cli sessions --print)"
assert_eq "$out" "fallback" "awk ignores session models inside a root array"

printf '%s\n' '{"model":"llama3.2\u003alatest"}' > "$SESSIONS_DIR/fallback_2026-01-05.json"
out="$(WEZTERM_OLLAMA_JSON_PARSER=awk WEZTERM_OLLAMA_SESSIONS_DIR="$SESSIONS_DIR" MOCK_FZF_LINE=1 run_cli sessions --print)"
assert_eq "$out" "llama3.2:latest" "awk decodes escaped ASCII in session model names"

printf '%s\n' '{"m\u006fdel":"llama3.2:latest"}' > "$SESSIONS_DIR/fallback_2026-01-05.json"
out="$(WEZTERM_OLLAMA_JSON_PARSER=awk WEZTERM_OLLAMA_SESSIONS_DIR="$SESSIONS_DIR" MOCK_FZF_LINE=1 run_cli sessions --print)"
assert_eq "$out" "llama3.2:latest" "awk decodes escaped ASCII in the session model key"

# Duplicate top-level JSON keys use last-key-wins semantics across all parsers
printf '%s\n' '{"model":"first","model":"second"}' > "$SESSIONS_DIR/fallback_2026-01-05.json"
for backend in jq python3 awk; do
  if [[ "$backend" != "awk" ]] && ! command -v "$backend" >/dev/null 2>&1; then
    continue
  fi
  out="$(WEZTERM_OLLAMA_JSON_PARSER="$backend" WEZTERM_OLLAMA_SESSIONS_DIR="$SESSIONS_DIR" MOCK_FZF_LINE=1 run_cli sessions --print)"
  assert_eq "$out" "second" "duplicate session model key uses last value via $backend"
done

printf '%s\n' '{"model":"safe","m\u006fdel":"\u001b[31mevil"}' > "$SESSIONS_DIR/fallback_2026-01-05.json"
for backend in jq python3 awk; do
  if [[ "$backend" != "awk" ]] && ! command -v "$backend" >/dev/null 2>&1; then
    continue
  fi
  set +e
  err="$(WEZTERM_OLLAMA_JSON_PARSER="$backend" WEZTERM_OLLAMA_SESSIONS_DIR="$SESSIONS_DIR" MOCK_FZF_LINE=1 run_cli sessions --print 2>&1)"
  rc=$?
  set -e
  assert_exit "$rc" 1 "duplicate session model key with unsafe last value rejected via $backend"
  assert_contains "$err" "invalid model name" "duplicate unsafe session model reports invalid model name via $backend"
done

printf '%s\n' '{"model":"first","model":null}' > "$SESSIONS_DIR/fallback_2026-01-05.json"
for backend in jq python3 awk; do
  if [[ "$backend" != "awk" ]] && ! command -v "$backend" >/dev/null 2>&1; then
    continue
  fi
  out="$(WEZTERM_OLLAMA_JSON_PARSER="$backend" WEZTERM_OLLAMA_SESSIONS_DIR="$SESSIONS_DIR" MOCK_FZF_LINE=1 run_cli sessions --print)"
  assert_eq "$out" "fallback" "duplicate null session model key falls back to filename via $backend"
done

reset_state
cat > "$STATE_DIR/ps.json" <<'EOF'
{"models":[{"name":"stale"}],"models":[{"name":"ok:latest","name":"\u001b[31m"},{"name":"live:latest"}]}
EOF
cat > "$STATE_DIR/tags.json" <<'EOF'
{"models":[{"name":"stale"}],"models":[{"name":"ok:latest","name":"\u001b[31m"},{"name":"live:latest","details":{"parameter_size":"7B","parameter_size":"\u001b[31m"},"size":100,"size":200}]}
EOF
for backend in jq python3 awk; do
  if [[ "$backend" != "awk" ]] && ! command -v "$backend" >/dev/null 2>&1; then
    continue
  fi
  out="$(WEZTERM_OLLAMA_JSON_PARSER="$backend" WEZTERM_OLLAMA_CACHE_TTL=0 run_cli models --running)"
  assert_eq "$out" "live:latest" "duplicate models/name keys use last value in /api/ps via $backend"

  out="$(WEZTERM_OLLAMA_JSON_PARSER="$backend" WEZTERM_OLLAMA_CACHE_TTL=0 run_cli models --json)"
  assert_eq "$out" '[{"name":"live:latest","params":"","size":200}]' "duplicate models/name/parameter_size/size keys use last value in /api/tags via $backend"
done

# Unicode-escaped JSON keys are recognized with last-key-wins semantics across all parsers
reset_state
cat > "$STATE_DIR/ps.json" <<'EOF'
{"models":[{"name":"stale"}],"m\u006fdels":[{"name":"safe:latest","n\u0061me":"\u001b[31m"},{"n\u0061me":"esc:latest"},{"name":"","mod\u0065l":"fallback:latest"}]}
EOF
cat > "$STATE_DIR/tags.json" <<'EOF'
{"models":[{"name":"stale"}],"m\u006fdels":[{"name":"safe:latest","n\u0061me":"\u001b[31m"},{"n\u0061me":"esc:latest","d\u0065tails":{"parameter_size":"7B","parameter_siz\u0065":"\u001b[31m"},"size":100,"s\u0069ze":200},{"name":"","mod\u0065l":"fallback:latest","d\u0065tails":{"parameter_siz\u0065":"3B"},"siz\u0065":99}]}
EOF
for backend in jq python3 awk; do
  if [[ "$backend" != "awk" ]] && ! command -v "$backend" >/dev/null 2>&1; then
    continue
  fi
  out="$(WEZTERM_OLLAMA_JSON_PARSER="$backend" WEZTERM_OLLAMA_CACHE_TTL=0 run_cli models --running)"
  assert_eq "$out" $'esc:latest\nfallback:latest' "escaped keys and duplicate unsafe overrides handled in /api/ps via $backend"

  out="$(WEZTERM_OLLAMA_JSON_PARSER="$backend" WEZTERM_OLLAMA_CACHE_TTL=0 run_cli models --json)"
  assert_eq "$out" '[{"name":"esc:latest","params":"","size":200},{"name":"fallback:latest","params":"3B","size":99}]' "escaped keys and duplicate overrides handled in /api/tags via $backend"
done

# Non-string truthy name falls back to model across all parsers
reset_state
cat > "$STATE_DIR/ps.json" <<'EOF'
{"models":[{"name":123,"model":"num:latest"},{"name":true,"model":"bool:latest"}]}
EOF
cat > "$STATE_DIR/tags.json" <<'EOF'
{"models":[{"name":123,"model":"num:latest","size":10},{"name":true,"model":"bool:latest","size":20}]}
EOF
for backend in jq python3 awk; do
  if [[ "$backend" != "awk" ]] && ! command -v "$backend" >/dev/null 2>&1; then
    continue
  fi
  out="$(WEZTERM_OLLAMA_JSON_PARSER="$backend" WEZTERM_OLLAMA_CACHE_TTL=0 run_cli models --running)"
  assert_eq "$out" $'num:latest\nbool:latest' "non-string name falls back to model in /api/ps via $backend"

  out="$(WEZTERM_OLLAMA_JSON_PARSER="$backend" WEZTERM_OLLAMA_CACHE_TTL=0 run_cli models --json)"
  assert_eq "$out" '[{"name":"num:latest","params":"","size":10},{"name":"bool:latest","params":"","size":20}]' "non-string name falls back to model in /api/tags via $backend"
done

# Trailing garbage, multiple root objects, and unclosed root objects are rejected across all parsers
for bad_payload in \
  '{"models":[{"name":"a"}]} GARBAGE' \
  '{"models":[{"name":"a"}]}{"models":[{"name":"b"}]}' \
  '{"models":[{"name":"a"}]'
do
  reset_state
  printf '%s\n' "$bad_payload" > "$STATE_DIR/ps.json"
  printf '%s\n' "$bad_payload" > "$STATE_DIR/tags.json"
  for backend in jq python3 awk; do
    if [[ "$backend" != "awk" ]] && ! command -v "$backend" >/dev/null 2>&1; then
      continue
    fi
    out="$(WEZTERM_OLLAMA_JSON_PARSER="$backend" WEZTERM_OLLAMA_CACHE_TTL=0 run_cli status --format json)"
    assert_contains "$out" '"status":"stopped"' "invalid root JSON rejected in /api/ps via $backend: $bad_payload"

    set +e
    WEZTERM_OLLAMA_JSON_PARSER="$backend" WEZTERM_OLLAMA_CACHE_TTL=0 run_cli models --json >/dev/null 2>&1
    rc=$?
    set -e
    assert_exit "$rc" 1 "invalid root JSON rejected in /api/tags via $backend: $bad_payload"
  done
done

# Nested arrays inside "models" are ignored without ending parsing early
for nested_payload in \
  '{"models":[[{"name":"nested"}],{"name":"real:latest","size":10}]}' \
  '{"models":[[],{"name":"real:latest","size":10}]}'
do
  reset_state
  printf '%s\n' "$nested_payload" > "$STATE_DIR/ps.json"
  printf '%s\n' "$nested_payload" > "$STATE_DIR/tags.json"
  for backend in jq python3 awk; do
    if [[ "$backend" != "awk" ]] && ! command -v "$backend" >/dev/null 2>&1; then
      continue
    fi
    out="$(WEZTERM_OLLAMA_JSON_PARSER="$backend" WEZTERM_OLLAMA_CACHE_TTL=0 run_cli models --running)"
    assert_eq "$out" "real:latest" "nested array ignored in /api/ps via $backend: $nested_payload"

    out="$(WEZTERM_OLLAMA_JSON_PARSER="$backend" WEZTERM_OLLAMA_CACHE_TTL=0 run_cli models --json)"
    assert_eq "$out" '[{"name":"real:latest","params":"","size":10}]' "nested array ignored in /api/tags via $backend: $nested_payload"
  done
done

# Large exact integer sizes must be preserved across jq, python3, and awk
# (including values > 2^53, >= 10^21 where jq floor emits scientific notation,
# and > 10^308 where float conversion overflows).
large_size="$(printf '1%0309d' 0)"
for backend in jq python3 awk; do
  if [[ "$backend" != "awk" ]] && ! command -v "$backend" >/dev/null 2>&1; then
    continue
  fi
  reset_state
  printf '{"models":[{"name":"p53","size":9007199254740993},{"name":"s21","size":1000000000000000000000},{"name":"large","size":%s}]}\n' "$large_size" > "$STATE_DIR/tags.json"
  out="$(WEZTERM_OLLAMA_JSON_PARSER="$backend" WEZTERM_OLLAMA_CACHE_TTL=0 run_cli models --json)"
  assert_eq "$out" '[{"name":"p53","params":"","size":9007199254740993},{"name":"s21","params":"","size":1000000000000000000000},{"name":"large","params":"","size":'"$large_size"'}]' "$backend preserves large integer sizes"
done

# Non-finite overflow float sizes (e.g. 1e999), scientific notation, negative zero, and fractional sizes
reset_state
cat > "$STATE_DIR/tags.json" <<'EOF'
{"models":[{"name":"huge:latest","size":1e999},{"name":"sci:latest","size":1e5},{"name":"sci20:latest","size":1e20},{"name":"scifrac20:latest","size":1.5e20},{"name":"sci21:latest","size":1e21},{"name":"frac:latest","size":1.5e3},{"name":"dec:latest","size":1.9},{"name":"neg:latest","size":-5},{"name":"negzero:latest","size":-0},{"name":"negzerofloat:latest","size":-0.0},{"name":"dup:latest","size":100,"size":1e999}]}
EOF
for backend in jq python3 awk; do
  if [[ "$backend" != "awk" ]] && ! command -v "$backend" >/dev/null 2>&1; then
    continue
  fi
  out="$(WEZTERM_OLLAMA_JSON_PARSER="$backend" WEZTERM_OLLAMA_CACHE_TTL=0 run_cli models --json)"
  assert_eq "$out" '[{"name":"huge:latest","params":"","size":0},{"name":"sci:latest","params":"","size":100000},{"name":"sci20:latest","params":"","size":100000000000000000000},{"name":"scifrac20:latest","params":"","size":150000000000000000000},{"name":"sci21:latest","params":"","size":1000000000000000000000},{"name":"frac:latest","params":"","size":1500},{"name":"dec:latest","params":"","size":1},{"name":"neg:latest","params":"","size":0},{"name":"negzero:latest","params":"","size":0},{"name":"negzerofloat:latest","params":"","size":0},{"name":"dup:latest","params":"","size":0}]' "float/scientific/overflow sizes normalized in /api/tags via $backend"
done

# Malformed numeric size token with trailing junk is rejected across all parsers
reset_state
cat > "$STATE_DIR/tags.json" <<'EOF'
{"models":[{"name":"badnum:latest","size":123abc}]}
EOF
for backend in jq python3 awk; do
  if [[ "$backend" != "awk" ]] && ! command -v "$backend" >/dev/null 2>&1; then
    continue
  fi
  set +e
  WEZTERM_OLLAMA_JSON_PARSER="$backend" WEZTERM_OLLAMA_CACHE_TTL=0 run_cli models --json >/dev/null 2>&1
  rc=$?
  set -e
  assert_exit "$rc" 1 "malformed numeric size token rejected via $backend"
done

# Invalid JSON escapes and truncated \u escapes rejected across all parsers
for bad_esc_payload in \
  '{"models":[{"name":"ok:1"},{"name":"bad\x1b"}]}' \
  '{"models":[{"name":"foo\u001"}]}' \
  '{"models":[{"name":"ok:1","details":{"parameter_size":"7\xB"}}]}'
do
  reset_state
  printf '%s\n' "$bad_esc_payload" > "$STATE_DIR/ps.json"
  printf '%s\n' "$bad_esc_payload" > "$STATE_DIR/tags.json"
  for backend in jq python3 awk; do
    if [[ "$backend" != "awk" ]] && ! command -v "$backend" >/dev/null 2>&1; then
      continue
    fi
    out="$(WEZTERM_OLLAMA_JSON_PARSER="$backend" WEZTERM_OLLAMA_CACHE_TTL=0 run_cli status --format json)"
    assert_contains "$out" '"status":"stopped"' "invalid JSON escape rejected in /api/ps via $backend: $bad_esc_payload"

    set +e
    WEZTERM_OLLAMA_JSON_PARSER="$backend" WEZTERM_OLLAMA_CACHE_TTL=0 run_cli models --json >/dev/null 2>&1
    rc=$?
    set -e
    assert_exit "$rc" 1 "invalid JSON escape rejected in /api/tags via $backend: $bad_esc_payload"
  done
done

# Unescaped C0 control characters inside JSON strings are invalid JSON across all parsers
for raw_ctrl_payload in \
  $'{"models":[{"name":"ok:1","note":"line1\nline2"}]}' \
  $'{"models":[{"name":"ok:1","note":"a\tb"}]}' \
  $'{"models":[{"name":"ok:1","note":"\033[31m"}]}' \
  $'{"models":[{"name":"bad\033name:1"}]}'
do
  reset_state
  printf '%s\n' "$raw_ctrl_payload" > "$STATE_DIR/ps.json"
  printf '%s\n' "$raw_ctrl_payload" > "$STATE_DIR/tags.json"
  for backend in jq python3 awk; do
    if [[ "$backend" != "awk" ]] && ! command -v "$backend" >/dev/null 2>&1; then
      continue
    fi
    out="$(WEZTERM_OLLAMA_JSON_PARSER="$backend" WEZTERM_OLLAMA_CACHE_TTL=0 run_cli status --format json)"
    assert_contains "$out" '"status":"stopped"' "unescaped control char rejected in /api/ps via $backend"

    set +e
    WEZTERM_OLLAMA_JSON_PARSER="$backend" WEZTERM_OLLAMA_CACHE_TTL=0 run_cli models --json >/dev/null 2>&1
    rc=$?
    set -e
    assert_exit "$rc" 1 "unescaped control char rejected in /api/tags via $backend"
  done
done

# Unbalanced brackets, trailing commas, and stray tokens are rejected across all parsers
for bad_struct_payload in \
  '{"models":[{"name":"a"}]]}' \
  '{"models":[{"name":"a"},{"name":"b"}],}' \
  '{"models":[{"name":"a"},]}' \
  '{"models":[{"name":"a"}] extra}' \
  '{"models":[{"name":"ok"},\]}' \
  '{"models":[{"name":"a"}],"x":truex}' \
  '{"models":[{"name":"a"}],"x":fals}' \
  '{"models":[{"name":"a"}],"x":nul}' \
  '{"models":[{"name":"a"}],"x":}' \
  '{"models":[,{"name":"a"}]}' \
  '{"models":[{"name":"a"}],"x"::1}' \
  '{"models":[{"name":"a"}],"x":{"a"}}' \
  '{"models":[{"name":"a"}],"x":[1,,2]}' \
  '{"models":[{"name":"a"}],"x":1e}'
do
  reset_state
  printf '%s\n' "$bad_struct_payload" > "$STATE_DIR/ps.json"
  printf '%s\n' "$bad_struct_payload" > "$STATE_DIR/tags.json"
  for backend in jq python3 awk; do
    if [[ "$backend" != "awk" ]] && ! command -v "$backend" >/dev/null 2>&1; then
      continue
    fi
    out="$(WEZTERM_OLLAMA_JSON_PARSER="$backend" WEZTERM_OLLAMA_CACHE_TTL=0 run_cli status --format json)"
    assert_contains "$out" '"status":"stopped"' "malformed JSON rejected in /api/ps via $backend: $bad_struct_payload"

    set +e
    WEZTERM_OLLAMA_JSON_PARSER="$backend" WEZTERM_OLLAMA_CACHE_TTL=0 run_cli models --json >/dev/null 2>&1
    rc=$?
    set -e
    assert_exit "$rc" 1 "malformed JSON rejected in /api/tags via $backend: $bad_struct_payload"
  done
done

# Non-JSON whitespace (\v, \f) is rejected outside strings across all parsers (RFC 8259)
for bad_ws_payload in \
  $'{"models":[{"name":"a"}],"x":\f1}' \
  $'{"models":[{"name":"a"}],"x":\v1}' \
  $'\f{"models":[{"name":"a"}]}' \
  $'{"models":[{"name":"a"}]}\v'
do
  reset_state
  printf '%s\n' "$bad_ws_payload" > "$STATE_DIR/ps.json"
  printf '%s\n' "$bad_ws_payload" > "$STATE_DIR/tags.json"
  for backend in jq python3 awk; do
    if [[ "$backend" != "awk" ]] && ! command -v "$backend" >/dev/null 2>&1; then
      continue
    fi
    out="$(WEZTERM_OLLAMA_JSON_PARSER="$backend" WEZTERM_OLLAMA_CACHE_TTL=0 run_cli status --format json)"
    assert_contains "$out" '"status":"stopped"' "non-JSON whitespace rejected in /api/ps via $backend"

    set +e
    WEZTERM_OLLAMA_JSON_PARSER="$backend" WEZTERM_OLLAMA_CACHE_TTL=0 run_cli models --json >/dev/null 2>&1
    rc=$?
    set -e
    assert_exit "$rc" 1 "non-JSON whitespace rejected in /api/tags via $backend"
  done
done

# Legacy empty session file with underscores in model name preserves model prefix
rm -rf "${SESSIONS_DIR:?}"/*
touch "$SESSIONS_DIR/qwen_2.5_2026-01-05.json"
out="$(WEZTERM_OLLAMA_SESSIONS_DIR="$SESSIONS_DIR" MOCK_FZF_LINE=1 run_cli sessions --print)"
assert_eq "$out" "qwen_2.5" "legacy session fallback strips only trailing date suffix"

# Leading-zero select inputs do not trigger bash octal errors
reset_state
cat > "$STATE_DIR/tags.json" <<'EOF'
{"models":[
  {"name":"llama3.2:latest","size":2147483648,"details":{"parameter_size":"3B"}},
  {"name":"qwen2.5:7b","size":5368709120,"details":{"parameter_size":"7B"}}
]}
EOF
out="$(printf '02\n' | WEZTERM_OLLAMA_NO_FZF=1 run_cli pick --print 2>/dev/null)"
assert_eq "$out" "qwen2.5:7b" "select fallback accepts leading-zero selection 02"

set +e
err="$(printf '08\n' | WEZTERM_OLLAMA_NO_FZF=1 run_cli pick --print 2>&1)"
rc=$?
set -e
assert_exit "$rc" 1 "select fallback rejects out-of-range 08 cleanly"
assert_contains "$err" "selection out of range" "select fallback 08 reports out-of-range instead of octal error"

# Huge digit strings do not wrap around 64-bit bash arithmetic to select item 1 or 2
for huge_idx in "18446744073709551617" "18446744073709551618" "99999999999999999999999999"; do
  set +e
  err="$(printf '%s\n' "$huge_idx" | WEZTERM_OLLAMA_NO_FZF=1 run_cli pick --print 2>&1)"
  rc=$?
  set -e
  assert_exit "$rc" 1 "select fallback rejects overflowing index $huge_idx"
  assert_contains "$err" "selection out of range" "select fallback $huge_idx reports out-of-range instead of wrapping"
done

out="$(printf '00000000000000000000000002\n' | WEZTERM_OLLAMA_NO_FZF=1 run_cli pick --print 2>/dev/null)"
assert_eq "$out" "qwen2.5:7b" "select fallback accepts heavily zero-padded valid selection"

# chat stops parsing options after -- and rejects extra positional args
set +e
err="$(run_cli chat llama3.2 -- --target inplace 2>&1)"
rc=$?
set -e
assert_exit "$rc" 1 "chat stops parsing options after --"
assert_contains "$err" "unexpected argument" "chat reports unexpected positional arg after --"

# Host URLs containing control characters or C1/bidi controls are rejected
for bad_host in $'http://127.0.0.1:11434\x1b]0;pwned\x07' $'http://127.0.0.1:11434/\xc2\x9b31m' $'http://127.0.0.1:11434/\xe2\x80\xae'; do
  set +e
  err="$(OLLAMA_HOST="$bad_host" run_cli status --format json 2>&1)"
  rc=$?
  set -e
  assert_exit "$rc" 1 "host with control/bidi characters rejected"
  assert_contains "$err" "control characters" "host control error is actionable"
done

# Scheme-less OLLAMA_HOST shorthands match Ollama CLI (default port 11434, host 127.0.0.1, IPv6 brackets)
reset_state
cat > "$STATE_DIR/ps.json" <<'EOF'
{"models":[]}
EOF
for pair in \
  "0.0.0.0|http://0.0.0.0:11434" \
  "gpu-box|http://gpu-box:11434" \
  ":8080|http://127.0.0.1:8080" \
  "::1|http://[::1]:11434" \
  "[::1]|http://[::1]:11434" \
  "[::1]:9000|http://[::1]:9000" \
  '  "gpu-box:11500"  |http://gpu-box:11500' \
  "gpu-box:0|http://gpu-box:11434" \
  ":0|http://127.0.0.1:11434" \
  "gpu-box:00080|http://gpu-box:80" \
  "gpu-box:011434|http://gpu-box:11434" \
  "[::1]:00080|http://[::1]:80" \
  ":00080|http://127.0.0.1:80" \
  "http://gpu-box:0|http://gpu-box:80" \
  "https://gpu-box:00000|https://gpu-box:443" \
  "http://localhost:00080|http://localhost:80" \
  "http://[::1]:0|http://[::1]:80" \
  "http://user:pass@gpu-box:00080/base|http://user:pass@gpu-box:80/base" \
  "http://gpu-box:00080?v=1|http://gpu-box:80?v=1" \
  "http://gpu-box:99999|http://gpu-box:80" \
  "http://gpu-box|http://gpu-box" \
  "HTTP://gpu-box:11434|http://gpu-box:11434" \
  "HTTPS://ollama.example.com|https://ollama.example.com" \
  "http://::1|http://[::1]" \
  "http://[::1|http://[::1]" \
  "http://::1]|http://[::1]" \
  "http://[[::1|http://[::1]" \
  "http://user@[::1|http://user@[::1]" \
  "https://[2001:db8::1/base|https://[2001:db8::1]/base" \
  "https://2001:db8::1]/base|https://[2001:db8::1]/base" \
  "https://2001:db8::1/base|https://[2001:db8::1]/base" \
  "http://[gpu-box]:8080|http://gpu-box:8080" \
  "[gpu-box]:8080|http://gpu-box:8080" \
  "http://[[gpu-box]]:8080|http://gpu-box:8080" \
  "[[gpu-box]]:8080|http://gpu-box:8080" \
  "http://[]:8080|http://127.0.0.1:8080" \
  "[]:8080|http://127.0.0.1:8080" \
  "http://[[]]:8080|http://127.0.0.1:8080" \
  "[[]]:8080|http://127.0.0.1:8080" \
  "http://[[::1]]:8080|http://[::1]:8080" \
  "[[::1]]:8080|http://[::1]:8080" \
  "http://[::1]]:8080|http://[::1]:8080" \
  "[::1]]:8080|http://[::1]:8080" \
  "http://[[::1]:8080|http://[::1]:8080" \
  "[[::1]:8080|http://[::1]:8080" \
  "http://user:pass@[[::1]]:8080/v1|http://user:pass@[::1]:8080/v1" \
  "http://[127.0.0.1]|http://127.0.0.1" \
  "[127.0.0.1]|http://127.0.0.1:11434" \
  "http://[gpu-box]|http://gpu-box" \
  "[gpu-box]|http://gpu-box:11434" \
  "http://[[::1]]|http://[::1]" \
  "[[::1]]|http://[::1]:11434" \
  "http://[]|http://127.0.0.1" \
  "[]|http://127.0.0.1:11434" \
  "[[::1|http://[::1]:11434" \
  "127.0.0.1:11434?v=1|http://127.0.0.1:11434?v=1" \
  "127.0.0.1:11434#frag|http://127.0.0.1:11434#frag" \
  "gpu-box?v=1|http://gpu-box:11434?v=1" \
  "user:pass@gpu-box:11434|http://user:pass@gpu-box:11434" \
  "user:pass@gpu-box|http://user:pass@gpu-box:11434" \
  "user@[::1]|http://user@[::1]:11434" \
  "user:pass@[::1]:8080|http://user:pass@[::1]:8080" \
  "user@:8080|http://user@127.0.0.1:8080" \
  "user:pass@2001:db8::1|http://user:pass@[2001:db8::1]:11434"
do
  raw_host="${pair%%|*}"
  expected_host="${pair#*|}"
  out="$(OLLAMA_HOST="$raw_host" WEZTERM_OLLAMA_CACHE_TTL=0 run_cli status --format json)"
  assert_contains "$out" "\"host\":\"$expected_host\"" "OLLAMA_HOST=$raw_host normalized to $expected_host"
done

# Leading-zero ports and default-port fallbacks share the same cache key
reset_state
cat > "$STATE_DIR/ps.json" <<'EOF'
{"models":[{"name":"llama3.2:latest"}]}
EOF
out="$(OLLAMA_HOST="http://localhost:00080" run_cli status --format plain)"
assert_eq "$out" "🦙 ● llama3.2" "leading-zero port fetches status"
out="$(OLLAMA_HOST="http://localhost:80" run_cli status --format plain)"
assert_eq "$out" "🦙 ● llama3.2" "canonical port reuses cache from leading-zero port"
curl_count="$(wc -l < "$STATE_DIR/curl.calls" | tr -d ' ')"
assert_eq "$curl_count" "1" "leading-zero and canonical port share cache key"

# Host URLs with empty authority before query/fragment or after userinfo are rejected
for bad_host in "http://?foo=bar" "http://#frag" "http://user@/path" "?foo=bar" "#frag" "user@" "user@?v=1"; do
  set +e
  err="$(OLLAMA_HOST="$bad_host" run_cli status 2>&1)"
  rc=$?
  set -e
  assert_exit "$rc" 1 "empty-authority host rejected: $bad_host"
  assert_contains "$err" "must include a hostname" "empty-authority error actionable"
done

# curl disables URL globbing and bounds response size
reset_state
cat > "$STATE_DIR/ps.json" <<'EOF'
{"models":[{"name":"llama3.2:latest"}]}
EOF
out="$(WEZTERM_OLLAMA_CACHE_TTL=0 run_cli status --format plain)"
assert_eq "$out" "🦙 ● llama3.2" "status succeeds with bounded curl flags"
curl_args="$(cat "$STATE_DIR/curl.calls")"
assert_contains "$curl_args" "--globoff" "curl runs with --globoff"
assert_contains "$curl_args" "--max-filesize 8388608" "curl bounds response size"

# Symlinked WEZTERM_OLLAMA_SESSIONS_DIR lists regular session files while ignoring symlinked .json entries inside
reset_state
mkdir -p "$TMPDIR_TEST/real-sessions"
cat > "$TMPDIR_TEST/real-sessions/20261201T100000Z-a1b2c3d4.json" <<'EOF'
{"format":"wezterm-ollama-session","version":1,"model":"llama3.2:latest","messages":[{"role":"user","content":"hi"}]}
EOF
cat > "$TMPDIR_TEST/outside.json" <<'EOF'
{"format":"wezterm-ollama-session","version":1,"model":"outside-secret","messages":[{"role":"user","content":"hi"}]}
EOF
ln -s "$TMPDIR_TEST/outside.json" "$TMPDIR_TEST/real-sessions/20261202T100000Z-ffffffff.json"
ln -s "$TMPDIR_TEST/real-sessions" "$TMPDIR_TEST/symlink-sessions"
out="$(WEZTERM_OLLAMA_SESSIONS_DIR="$TMPDIR_TEST/symlink-sessions" MOCK_FZF_LINE=1 run_cli sessions --print)"
assert_eq "$out" "llama3.2:latest" "sessions traverses symlinked sessions dir and ignores symlinked session files inside"

# ---------------------------------------------------------------------------
# 7b. Hardened curl flags and session safety (JSON escapes + filenames)
# ---------------------------------------------------------------------------
reset_state
cat > "$STATE_DIR/ps.json" <<'EOF'
{"models":[{"name":"phi3:mini"}]}
EOF
WEZTERM_OLLAMA_CACHE_TTL=0 run_cli status --format plain >/dev/null
curl_line="$(tail -n 1 "$STATE_DIR/curl.calls")"
assert_contains " $curl_line " " --globoff " "curl uses --globoff"
assert_contains " $curl_line " " --max-filesize " "curl bounds response size with --max-filesize"

# sessions rejects session JSON files whose model contains C0/C1/bidi escapes across all parsers
rm -rf "${SESSIONS_DIR:?}"/*
for bad_model_json in \
  '{"format":"wezterm-ollama-session","version":1,"model":"bad\u009d52;c;cHduZWQ=\u009c","messages":[{"role":"user","content":"hi"}]}' \
  '{"format":"wezterm-ollama-session","version":1,"model":"llama3\u0000evil","messages":[{"role":"user","content":"hi"}]}' \
  '{"format":"wezterm-ollama-session","version":1,"model":"llama3\n","messages":[{"role":"user","content":"hi"}]}' \
  '{"format":"wezterm-ollama-session","version":1,"model":"\n","messages":[{"role":"user","content":"hi"}]}'
do
  printf '%s\n' "$bad_model_json" > "$SESSIONS_DIR/fallback_20261201T100000Z-deadbeef.json"
  for backend in jq python3 awk; do
    if [[ "$backend" != "awk" ]] && ! command -v "$backend" >/dev/null 2>&1; then
      continue
    fi
    set +e
    err="$(WEZTERM_OLLAMA_JSON_PARSER="$backend" WEZTERM_OLLAMA_SESSIONS_DIR="$SESSIONS_DIR" MOCK_FZF_LINE=1 run_cli sessions --print 2>&1)"
    rc=$?
    set -e
    assert_exit "$rc" 1 "sessions rejects unsafe model from JSON via $backend ($bad_model_json)"
    assert_contains "$err" "invalid model name" "sessions reports invalid model name via $backend"
  done
done

# sessions skips filenames containing control characters or tabs
rm -rf "${SESSIONS_DIR:?}"/*
touch "$SESSIONS_DIR/$(printf 'evil\033[31m_2026.json')"
touch "$SESSIONS_DIR/$(printf 'tab\tname_2026.json')"
touch "$SESSIONS_DIR/safe_2026-01-01.json"
out="$(WEZTERM_OLLAMA_SESSIONS_DIR="$SESSIONS_DIR" MOCK_FZF_LINE=1 run_cli sessions --print)"
assert_eq "$out" "safe" "sessions skips filenames with control characters or tabs"
fzf_in="$(cat "$STATE_DIR/fzf.input")"
assert_eq "$fzf_in" $'safe_2026-01-01\tsafe_2026-01-01' "only safe session filename reaches picker"

# awk session parser enforces single closed root object and valid JSON escapes (matching jq/python3)
rm -rf "${SESSIONS_DIR:?}"/*
printf '{"other":1}{"model":"injected"}\n' > "$SESSIONS_DIR/fallback_2026-01-01.json"
for backend in jq python3 awk; do
  if [[ "$backend" != "awk" ]] && ! command -v "$backend" >/dev/null 2>&1; then
    continue
  fi
  out="$(WEZTERM_OLLAMA_JSON_PARSER="$backend" WEZTERM_OLLAMA_SESSIONS_DIR="$SESSIONS_DIR" MOCK_FZF_LINE=1 run_cli sessions --print)"
  assert_eq "$out" "fallback" "trailing JSON object ignored via $backend"
done

for invalid_json in \
  '{"model":"truncated"' \
  '{"model":"foo\xbar"' \
  '{"model":"foo\u001"' \
  '{"model":"ok","other":"bad\x1b"}' \
  '{"model":"ok","other":"bad\u001"}' \
  $'{"model":"ok","other":"line1\nline2"}' \
  $'{"model":"ok","other":"a\tb"}' \
  $'{"model":"ok","other":"\033[31m"}' \
  $'{"model":"bad\033model"}' \
  '{"model":"ok","x":[1]]}' \
  '{"model":"ok","x":[1],}' \
  '{"model":"ok","x":\u0061}' \
  '{"model":"ok","x":[] extra}' \
  '{"model":"ok","x":truex}' \
  '{"model":"ok","x":}' \
  '{"model":"ok","x":[1,,2]}' \
  '{"model":"ok","x":{"a"}}' \
  '{"model":"ok","x"::1}' \
  '{"model":"ok","x":"model":"bad"}' \
  '{"model":"ok","x":1e}' \
  $'{"model":"ok","x":\f1}' \
  $'{"model":"ok","x":\v1}' \
  $'\f{"model":"ok"}' \
  $'{"model":"ok"}\v'
do
  printf '%s\n' "$invalid_json" > "$SESSIONS_DIR/fallback_2026-01-01.json"
  for backend in jq python3 awk; do
    if [[ "$backend" != "awk" ]] && ! command -v "$backend" >/dev/null 2>&1; then
      continue
    fi
    out="$(WEZTERM_OLLAMA_JSON_PARSER="$backend" WEZTERM_OLLAMA_SESSIONS_DIR="$SESSIONS_DIR" MOCK_FZF_LINE=1 run_cli sessions --print)"
    assert_eq "$out" "fallback" "invalid JSON ($invalid_json) ignored via $backend"
  done
done

printf '%s\n' '{"model":"ok","other":"a\\b\n\t\r\b\f\/\"c\u0041"}' > "$SESSIONS_DIR/fallback_2026-01-01.json"
for backend in jq python3 awk; do
  if [[ "$backend" != "awk" ]] && ! command -v "$backend" >/dev/null 2>&1; then
    continue
  fi
  out="$(WEZTERM_OLLAMA_JSON_PARSER="$backend" WEZTERM_OLLAMA_SESSIONS_DIR="$SESSIONS_DIR" MOCK_FZF_LINE=1 run_cli sessions --print)"
  assert_eq "$out" "ok" "valid escapes in sibling session field accepted via $backend"
done

# Newline-containing session filenames do not leak split fragments into the picker
# (even when a file matching the trailing fragment exists in the current directory).
rm -rf "${SESSIONS_DIR:?}"/*
mkdir -p "$TMPDIR_TEST/cwd-collision"
touch "$SESSIONS_DIR/"$'evil\nfake_2026-01-02.json'
touch "$TMPDIR_TEST/cwd-collision/fake_2026-01-02.json"
touch "$SESSIONS_DIR/safe_2026-01-01.json"
out="$(cd "$TMPDIR_TEST/cwd-collision" && WEZTERM_OLLAMA_SESSIONS_DIR="$SESSIONS_DIR" MOCK_FZF_LINE=1 run_cli sessions --print)"
assert_eq "$out" "safe" "sessions ignores newline-split filename fragments"
fzf_in="$(cat "$STATE_DIR/fzf.input")"
assert_eq "$fzf_in" $'safe_2026-01-01\tsafe_2026-01-01' "newline-split filename fragments do not reach picker"

# ---------------------------------------------------------------------------
# 8. Shell integration smoke tests (POSIX sh, bash, zsh)
# ---------------------------------------------------------------------------
sh -c ". '$REPO_ROOT/shell/wezterm-ollama.sh' && type ollama_pick >/dev/null && type ollama_status >/dev/null"
PASS=$((PASS + 1))

bash -c "source '$REPO_ROOT/shell/wezterm-ollama.sh' && declare -F ollama_chat >/dev/null && alias ollama-pick >/dev/null"
PASS=$((PASS + 1))

if command -v zsh >/dev/null 2>&1; then
  zsh -fc "source '$REPO_ROOT/shell/wezterm-ollama.zsh' && (( \$+functions[ollama-pick] )) && (( \$+functions[ollama-chat] )) && (( \$+functions[ollama-status] )) && (( \$+functions[ollama-models] )) && (( \$+functions[ollama-sessions] ))"
  PASS=$((PASS + 1))
fi

printf 'all CLI tests passed (%d assertions)\n' "$PASS"
