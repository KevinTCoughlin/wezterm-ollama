LUA ?= $(shell command -v lua5.4 || command -v lua || command -v luajit || echo lua)
LUAC ?= $(shell command -v luac5.4 || command -v luac || true)
PYTHON ?= python3
PREFIX ?= $(HOME)/.local
BINDIR ?= $(PREFIX)/bin

.PHONY: chat check http install-cli integration syntax test test-cli test-lua

check: syntax test http chat

syntax:
	@if [ -n "$(LUAC)" ]; then \
		$(LUAC) -p plugin/init.lua tests/test_plugin.lua tests/test_http.lua tests/test_sessions.lua \
			tests/wezterm_config.lua; \
	elif command -v luajit >/dev/null 2>&1; then \
		luajit -bl plugin/init.lua >/dev/null && \
		luajit -bl tests/test_plugin.lua >/dev/null && \
		luajit -bl tests/test_http.lua >/dev/null && \
		luajit -bl tests/test_sessions.lua >/dev/null && \
		luajit -bl tests/wezterm_config.lua >/dev/null; \
	else \
		echo "No Lua syntax checker (luac/luajit) found" >&2; exit 1; \
	fi
	$(PYTHON) -c 'import ast, sys; [ast.parse(open(f).read(), f) for f in sys.argv[1:]]' \
		helpers/chat.py tests/fake_ollama.py tests/test_chat.py
	bash -n bin/wezterm-ollama tests/test_cli.sh
	sh -n shell/wezterm-ollama.sh
	@if command -v zsh >/dev/null 2>&1; then zsh -n shell/wezterm-ollama.zsh; fi

test-lua:
	$(LUA) tests/test_plugin.lua

test-cli:
	bash tests/test_cli.sh

test: test-lua test-cli

install-cli:
	install -d "$(BINDIR)"
	install -m 755 bin/wezterm-ollama "$(BINDIR)/wezterm-ollama"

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
