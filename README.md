# wezterm-ollama

[![CI](https://github.com/KevinTCoughlin/wezterm-ollama/actions/workflows/ci.yml/badge.svg)](https://github.com/KevinTCoughlin/wezterm-ollama/actions/workflows/ci.yml)
[![Version](https://img.shields.io/github/v/tag/KevinTCoughlin/wezterm-ollama)](https://github.com/KevinTCoughlin/wezterm-ollama/releases)
[![License](https://img.shields.io/badge/license-MIT-green.svg)](LICENSE)

Wezterm plugin for [Ollama](https://ollama.ai) integration with model selection, status bar display, and quick chat.

## Features

- **Model Selector** - InputSelector dropdown with fuzzy search
- **Status Bar** - Shows Ollama server status and currently loaded model
- **Quick Chat** - One-key launch of your preferred model
- **Safe Chat Tabs** - Model output is shown as plain text, so a model cannot
  write your clipboard (OSC 52), plant links or retitle tabs
- **Smart DateTime** - Compact date/time display for status bar
- **Auto-Detection** - Automatically finds the Ollama binary
- **Cross-Platform** - Works on macOS (Intel/Apple Silicon) and Linux

## Installation

### From GitHub (Recommended)

```lua
local ollama = wezterm.plugin.require("https://github.com/KevinTCoughlin/wezterm-ollama")
```

### Local Development

```lua
local ollama = wezterm.plugin.require("file:///absolute/path/to/wezterm-ollama")
```

## Quick Start

```lua
local wezterm = require("wezterm")
local config = wezterm.config_builder()

-- Load plugin
local ollama = wezterm.plugin.require("https://github.com/KevinTCoughlin/wezterm-ollama")

-- Apply with defaults
ollama.apply_to_config(config)

return config
```

## Configuration

```lua
ollama.apply_to_config(config, {
  -- Ollama API
  host = "http://127.0.0.1:11434",  -- Ollama API URL (default: OLLAMA_HOST if set, see below)
  ollama_path = nil,                 -- Auto-detected if nil

  -- Chat tabs (see "Chat tabs and escape sequences" below)
  safe_chat = true,                  -- false: run `ollama run`, output unfiltered
  python_path = nil,                 -- Python 3.8+ for the chat client; auto-detected if nil

  -- Default model for quick chat (nil = opens model selector)
  default_model = "llama3.2",

  -- Caching
  cache_ttl = 30,          -- Seconds to cache model list
  update_interval = 15000, -- Milliseconds between status API checks

  -- Features
  save_sessions = false,
  sessions_dir = "~/.ollama/sessions",

  -- Keybindings (LEADER + key, set to false to disable)
  keys = {
    select_model = "i",      -- Model selector
    quick_chat = "o",        -- Quick chat with default model
    resume_session = "O",    -- Session picker (requires save_sessions)
  },

  -- Colors (Tokyo Night defaults)
  colors = {
    running = "#9ece6a",     -- Server running (green)
    stopped = "#f7768e",     -- Server stopped (red)
    model = "#7aa2f7",       -- Model name (blue)
    loading = "#e0af68",     -- Loading state (orange)
    separator = "#565f89",   -- Separators (gray)
    datetime = "#565f89",    -- Date/time (gray)
  },

  -- Status bar icon
  icon = "🦙",
})
```

## Status Bar Integration

The plugin exports functions for composing status bar elements:

```lua
wezterm.on("update-status", function(window, pane)
  local elements = {}

  -- Add Ollama status
  for _, e in ipairs(ollama.get_status_elements()) do
    table.insert(elements, e)
  end

  -- Add smart datetime
  for _, e in ipairs(ollama.get_datetime_elements()) do
    table.insert(elements, e)
  end

  window:set_right_status(wezterm.format(elements))
end)
```

### Status Display

| Display | Meaning |
|---------|---------|
| `🦙 ● llama3.2` | Server running, model loaded |
| `🦙 ● llama3.2 +1` | Server running, one more model loaded |
| `🦙 ● idle` | Server running, no model loaded |
| `🦙 ○ off` | Server not running |

## Custom Keybindings

If you prefer custom keybindings instead of LEADER-based ones:

```lua
-- Disable default keybindings
ollama.apply_to_config(config, {
  keys = {
    select_model = false,
    quick_chat = false,
  },
})

-- Add custom keybindings
table.insert(config.keys, {
  key = "i",
  mods = "OPT|SHIFT",
  action = ollama.create_model_selector_action(),
})

table.insert(config.keys, {
  key = "o",
  mods = "OPT|SHIFT",
  action = ollama.create_quick_chat_action({ default_model = "deepseek-r1:7b" }),
})
```

### Option precedence

Each helper (`create_*_action`, `get_status_elements`, `check_status`,
`fetch_models`, ...) resolves its options in this order, highest first:

1. The options passed to that call, such as
   `create_quick_chat_action({ default_model = "deepseek-r1:7b" })`.
2. The options given to `apply_to_config`, so a custom `host`, `ollama_path`
   or `icon` set there carries over to helpers you bind yourself.
3. For `host` only: `OLLAMA_HOST` from WezTerm's environment, read the way the
   `ollama` CLI reads it (`gpu-box`, `gpu-box:11434`, `0.0.0.0`,
   `https://ollama.example.com`). A value the plugin cannot use, such as a
   non-HTTP scheme, is logged and ignored.
4. The defaults (`M.defaults`).

`colors` and `keys` merge per field at every level. Call `apply_to_config`
before building your own bindings: a helper called earlier cannot see its
options. `OLLAMA_HOST` is read from
the environment WezTerm itself was started with. On macOS, WezTerm launched
from the Dock or Finder does not see a value exported only in your shell
profile; use `launchctl setenv OLLAMA_HOST ...` or set `host` explicitly.

## API Reference

### Functions

| Function | Description |
|----------|-------------|
| `apply_to_config(config, opts)` | Apply plugin to config with options |
| `get_status_elements(opts)` | Get status bar elements for Ollama |
| `get_datetime_elements(opts)` | Get smart datetime elements |
| `create_model_selector_action(opts)` | Create model selector action |
| `create_quick_chat_action(opts)` | Create quick chat action |
| `check_status(opts)` | Check Ollama server status: `"running"` or `"stopped"`, the first loaded model, and how many more are loaded |
| `fetch_models(opts)` | Fetch available models |
| `smart_datetime()` | Get formatted date/time string |

### Properties

| Property | Description |
|----------|-------------|
| `M._VERSION` | Plugin version (semver) |
| `M._LICENSE` | License (MIT) |
| `M._URL` | GitHub repository URL |
| `M.defaults` | Default configuration values |

## Requirements

- [Wezterm](https://wezterm.org) with plugin support
- [Ollama](https://ollama.ai) installed and running
- `curl` for API requests
- Python 3.8 or later for chat tabs (standard library only), unless
  `safe_chat = false`

The API checks are synchronous, bounded to one or two seconds, and cached to
avoid running a process on every status update. Set `update_interval` higher if
the Ollama host is remote or slow.

Model names and details from the server are shown in the status bar and the
selector, where WezTerm interprets escape sequences, so names with control
characters or invalid UTF-8 are skipped.

### Chat tabs and escape sequences

A model's reply is text from the server, and a terminal acts on escape
sequences in what it prints. A model, a remote `OLLAMA_HOST`, or anyone between
you and a plain `http://` host could send:

- OSC 52, which sets your clipboard (WezTerm has no setting to refuse it,
  globally or per pane);
- OSC 8 links whose target differs from their text, and OSC 0/2 title changes;
- the bracketed-paste end marker, cursor movement, or queries such as `CSI 6n`
  whose answers the terminal types into the chat as if you had.

So chat tabs run `helpers/chat.py`, a small client for Ollama's `/api/chat`
that ships with the plugin. It streams the reply and removes every escape
sequence (CSI, OSC, DCS, APC, PM, SOS), their 8-bit C1 forms, all other
control characters except newline and tab, and bidi overrides, and keeps the
text. A sequence split across streamed chunks is still removed whole. Error
messages from the server go through the same filter.

In the chat, Ctrl-C stops a reply, Ctrl-D or `/bye` exits, `/clear` forgets
the conversation, and `"""` starts and ends a multi-line message, as in
`ollama run`. It runs on `host` with `OLLAMA_HOST` and `OLLAMA_MODEL` set.
It does not pull models (run `ollama pull` first), and has no `/set`, `/load`
or image input; for those, set `safe_chat = false` to get `ollama run` back,
whose output goes to the terminal unfiltered. Either way, only point `host` at
servers you trust, preferably over `https://`.

## Troubleshooting

### Status shows "off" but Ollama is running

The plugin uses `127.0.0.1` instead of `localhost` because macOS may resolve `localhost` to IPv6, which Ollama doesn't support for the `/api/ps` endpoint.

### Model selector shows no models

1. Check Ollama is running: `ollama list`
2. Check API is accessible: `curl http://127.0.0.1:11434/api/tags`

Malformed responses and HTTP errors are treated as unavailable rather than
raising an error in the WezTerm configuration.

### Chat tab closes at once or says the helper is missing

Chat tabs need Python 3. If it is not in `/opt/homebrew/bin`, `/usr/local/bin`,
`/usr/bin` or WezTerm's `PATH`, set `python_path`. On Windows the default is
`python`. Run the client by hand to see errors:
`python3 helpers/chat.py --host http://127.0.0.1:11434 llama3.2`.

### Ollama binary not found

The plugin auto-detects common paths. If yours is different, specify it:

```lua
ollama.apply_to_config(config, {
  ollama_path = "/path/to/ollama",
})
```

## License

MIT

## Releases

User-visible changes are recorded in [CHANGELOG.md](CHANGELOG.md). Release tags
follow semantic versioning.

## Contributing

Run `make check` before opening a pull request (it needs `lua`, `luac`,
`curl` and `python3`). `make chat` runs only the chat client's tests; set
`TEST_SEED` to replay a property-test run. If WezTerm is installed, run
`make integration` to load the plugin with its real Lua API. Issues and PRs are
welcome at [GitHub](https://github.com/KevinTCoughlin/wezterm-ollama).
