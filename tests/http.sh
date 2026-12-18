#!/bin/sh
# Run tests/test_http.lua (the real curl) and tests/test_sessions.lua (the real
# chat helper) against tests/fake_ollama.py.
set -eu

LUA=${LUA:-lua}
PYTHON=${PYTHON:-python3}
cd "$(dirname "$0")/.."

work=$(mktemp -d)
server=
cleanup() {
  if [ -n "$server" ]; then kill "$server" 2>/dev/null || :; fi
  rm -rf "$work"
}
trap cleanup EXIT INT TERM

"$PYTHON" tests/fake_ollama.py >"$work/port" &
server=$!
tries=0
while [ ! -s "$work/port" ]; do
  tries=$((tries + 1))
  if [ "$tries" -gt 50 ]; then
    echo "fake Ollama server did not start" >&2
    exit 1
  fi
  sleep 0.1
done

port=$(cat "$work/port")
# OLLAMA_HOST in the scheme-less form the ollama CLI accepts.
FAKE_OLLAMA="http://127.0.0.1:$port" OLLAMA_HOST="127.0.0.1:$port/ok" TEST_TMPDIR="$work" \
  "$LUA" tests/test_http.lua
# The session picker with the real chat helper and a scratch sessions directory.
FAKE_OLLAMA="http://127.0.0.1:$port" TEST_TMPDIR="$work" PYTHON="$PYTHON" "$LUA" tests/test_sessions.lua
