LUA ?= lua
LUAC ?= luac

.PHONY: check http integration syntax test

check: syntax test http

syntax:
	$(LUAC) -p plugin/init.lua tests/test_plugin.lua tests/test_http.lua tests/wezterm_config.lua

test:
	$(LUA) tests/test_plugin.lua

# The real curl against a fake Ollama API on a free local port.
http:
	LUA=$(LUA) sh tests/http.sh

# show-keys exits 0 and falls back to the default config when the config file
# raises, so look for the plugin's LEADER bindings rather than the exit status.
# No `grep -q`: closing the pipe early makes wezterm panic on stdout.
integration:
	wezterm --config-file tests/wezterm_config.lua show-keys --lua | grep "mods = 'LEADER'" >/dev/null
