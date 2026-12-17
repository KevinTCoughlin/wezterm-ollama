LUA ?= lua
LUAC ?= luac
PYTHON ?= python3

.PHONY: chat check http integration syntax test

check: syntax test http chat

syntax:
	$(LUAC) -p plugin/init.lua tests/test_plugin.lua tests/test_http.lua tests/wezterm_config.lua
	$(PYTHON) -c 'import ast, sys; [ast.parse(open(f).read(), f) for f in sys.argv[1:]]' \
		helpers/chat.py tests/fake_ollama.py tests/test_chat.py

test:
	$(LUA) tests/test_plugin.lua

# The real curl against a fake Ollama API on a free local port.
http:
	LUA=$(LUA) PYTHON=$(PYTHON) sh tests/http.sh

# helpers/chat.py: the sanitizer, and the client against a fake Ollama that
# streams hostile output, piped and in a pty. TEST_SEED=n replays a run.
chat:
	$(PYTHON) -m unittest discover -s tests -p test_chat.py

# show-keys exits 0 and falls back to the default config when the config file
# raises, so look for the plugin's LEADER bindings rather than the exit status.
# No `grep -q`: closing the pipe early makes wezterm panic on stdout.
integration:
	wezterm --config-file tests/wezterm_config.lua show-keys --lua | grep "mods = 'LEADER'" >/dev/null
