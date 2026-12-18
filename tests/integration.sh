#!/bin/sh
# Load the plugin in the real WezTerm, without opening a window: the default
# key bindings, then the session picker's binding and the session list as
# WezTerm's own Lua reads it from helpers/chat.py. Needs wezterm on PATH.
set -eu

PYTHON=${PYTHON:-python3}
cd "$(dirname "$0")/.."

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT INT TERM

# show-keys exits 0 and falls back to the default config when the config file
# raises, so look for the plugin's LEADER bindings rather than the exit status.
# No `grep -q`: closing the pipe early makes wezterm panic on stdout.
wezterm --config-file tests/wezterm_config.lua show-keys --lua >"$work/keys"
grep "mods = 'LEADER'" "$work/keys" >/dev/null
if grep "key = 'O', mods = 'LEADER'" "$work/keys" >/dev/null; then
  echo "the session picker is bound without save_sessions" >&2
  exit 1
fi

# Two sessions written by the helper, and one hostile file dropped in.
"$PYTHON" -I - "$PWD/helpers" "$work/sessions" <<'PY'
import os
import sys

sys.path.insert(0, sys.argv[1])
import chat

store = chat.SessionStore(sys.argv[2])
for number, (model, question) in enumerate([("llama3.2:latest", "an older chat"), ("gemma:2b", "café \U0001f999?")]):
    session = chat.Session(store, model, "20261201T10000%dZ-0000000%d" % (number, number))
    session.add("user", question)
    session.add("assistant", "an answer")
    assert session.save() is None
    os.utime(store.path(session.id), (1800000000 + number, 1800000000 + number))
with open(os.path.join(sys.argv[2], "20261201T100009Z-00000009.json"), "w") as handle:
    handle.write('{"format":"wezterm-ollama-session","version":1,"model":"m","messages":[{"role":"user",'
                 '"content":"\\u001b]52;c;cHduZWQ=\\u0007\\u202ehostile\\u001b[2J title\\nline two"}]}')
os.utime(handle.name, (1800000009, 1800000009))
PY

TEST_REPO_DIR="$PWD" TEST_SESSIONS_DIR="$work/sessions" TEST_SESSIONS_OUT="$work/listed" TEST_PYTHON="$PYTHON" \
  wezterm --config-file tests/wezterm_config.lua show-keys --lua >"$work/keys"
grep "key = 'O', mods = 'LEADER'" "$work/keys" >/dev/null
printf '%s\n' \
  "20261201T100009Z-00000009	m	hostile title	1" \
  "20261201T100001Z-00000001	gemma:2b	café 🦙?	2" \
  "20261201T100000Z-00000000	llama3.2:latest	an older chat	2" >"$work/expected"
cmp "$work/expected" "$work/listed"
echo "wezterm integration passed"
