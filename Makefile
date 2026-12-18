LUA ?= lua
LUAC ?= luac
PYTHON ?= python3

.PHONY: chat check http integration syntax test

check: syntax test http chat

syntax:
	$(LUAC) -p plugin/init.lua tests/test_plugin.lua tests/test_http.lua tests/test_sessions.lua \
		tests/wezterm_config.lua
	$(PYTHON) -c 'import ast, sys; [ast.parse(open(f).read(), f) for f in sys.argv[1:]]' \
		helpers/chat.py tests/fake_ollama.py tests/test_chat.py

test:
	$(LUA) tests/test_plugin.lua

# The real curl, then the session picker with the real chat helper, against a
# fake Ollama API on a free local port.
http:
	LUA=$(LUA) PYTHON=$(PYTHON) sh tests/http.sh

# helpers/chat.py: the sanitizer, saved sessions (round trip, hostile files),
# and the client against a fake Ollama that streams hostile output, piped and
# in a pty. TEST_SEED=n replays a run.
chat:
	$(PYTHON) -m unittest discover -s tests -p test_chat.py

# The plugin loaded by the real WezTerm (no window): key bindings, and the
# session list through WezTerm's own run_child_process and json_parse.
integration:
	PYTHON=$(PYTHON) sh tests/integration.sh
