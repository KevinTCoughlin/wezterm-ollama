LUA ?= lua
LUAC ?= luac

.PHONY: check integration syntax test

check: syntax test

syntax:
	$(LUAC) -p plugin/init.lua tests/test_plugin.lua tests/wezterm_config.lua

test:
	$(LUA) tests/test_plugin.lua

# show-keys exits 0 and falls back to the default config when the config file
# raises, so look for the plugin's LEADER bindings rather than the exit status.
# No `grep -q`: closing the pipe early makes wezterm panic on stdout.
integration:
	wezterm --config-file tests/wezterm_config.lua show-keys --lua | grep "mods = 'LEADER'" >/dev/null
