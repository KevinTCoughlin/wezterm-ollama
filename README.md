# wezterm-ollama

[![CI](https://github.com/KevinTCoughlin/wezterm-ollama/actions/workflows/ci.yml/badge.svg)](https://github.com/KevinTCoughlin/wezterm-ollama/actions/workflows/ci.yml)
[![Version](https://img.shields.io/github/v/tag/KevinTCoughlin/wezterm-ollama)](https://github.com/KevinTCoughlin/wezterm-ollama/releases)
[![License](https://img.shields.io/badge/license-MIT-green.svg)](LICENSE)

Ollama integration for **WezTerm**, **Ghostty 1.4.0+**, and **Zsh/Bash/POSIX shells** — with model selection, status display, quick chat, and session resume.

## Features

- **WezTerm Lua Plugin** - Native `InputSelector` dropdown, right status bar, and `LEADER` keybindings
- **Ghostty 1.4.0+ & Standalone CLI (`bin/wezterm-ollama`)** - Works in Ghostty (native macOS AppleScript tabs/splits & Linux `+new-tab`), WezTerm, or any terminal
- **Fast Cached Starship Prompt** - `<5ms` disk-cached status module (`🦙 llama3.2`) that only shows when a model is loaded
- **Zero-Fork Shell Helpers** - Zsh (`shell/wezterm-ollama.zsh`) and POSIX/Bash (`shell/wezterm-ollama.sh`) functions + optional ZLE widgets
- **Safe Chat Tabs** - Model output is shown as plain text, so a model cannot write your clipboard (OSC 52), plant links or retitle tabs
- **Saved Sessions** (opt-in) - Chats are saved as they go; a picker reopens one with its history, or deletes it
- **Smart DateTime** - Compact date/time display for status bar
- **Auto-Detection & Cross-Platform** - Automatically finds `ollama` on macOS (Intel/Apple Silicon) and Linux

---

## Ghostty 1.4.0+ & Shell Setup

Ghostty uses a static configuration file without an embedded Lua runtime or status bar. `bin/wezterm-ollama` brings the full `wezterm-ollama` workflow to Ghostty and your shell with zero required dependencies beyond `curl` and standard POSIX tools (using `jq`/`python3`/`awk` for JSON and `fzf` with a `select` fallback).

### 1. Install the CLI

```bash
git clone https://github.com/KevinTCoughlin/wezterm-ollama.git
cd wezterm-ollama
make install-cli   # installs to ~/.local/bin/wezterm-ollama (override with PREFIX=...)
```

Make sure `~/.local/bin` is on your `PATH`.

### 2. Shell Integration (Zsh / Bash / POSIX)

Both scripts define lazy functions with **zero subprocess forks at source time** (safe for `<60ms` shell startup).

**Zsh (`~/.zshrc`):**

```zsh
source /path/to/wezterm-ollama/shell/wezterm-ollama.zsh

# Optional ZLE keybindings (widgets are registered automatically in interactive shells):
# bindkey '\eo' wezterm-ollama-pick-widget
# bindkey '^Xo' wezterm-ollama-chat-widget
```

**Bash / POSIX (`~/.bashrc` or `~/.profile`):**

```sh
. /path/to/wezterm-ollama/shell/wezterm-ollama.sh
```

Provided helpers: `ollama-pick`, `ollama-chat`, `ollama-status`, `ollama-models`, `ollama-sessions`.

### 3. Ghostty Keybindings (`~/.config/ghostty/config.ghostty`)

See [`ghostty/config.example`](ghostty/config.example) for a validated Ghostty 1.4.0+ snippet:

```ini
macos-applescript = true

keybind = ctrl+a>i=text:wezterm-ollama pick\n
keybind = ctrl+a>o=text:wezterm-ollama chat\n
keybind = ctrl+a>shift+o=text:wezterm-ollama sessions\n
keybind = ctrl+a>ctrl+i=text:wezterm-ollama pick --target=ghostty-split-right\n
```

On macOS, `--target auto` (the default) detects Ghostty (`TERM_PROGRAM=ghostty`) and uses Ghostty 1.4.0's built-in AppleScript dictionary (`new tab in front window with configuration ...` / `split ... direction right|down`). On Linux Ghostty, it uses `ghostty +new-tab -e ...`.

### 4. Starship Status Module (`~/.config/starship.toml`)

```toml
format = """$directory$git_branch$git_status${custom.ollama}$cmd_duration$line_break$character"""

[custom.ollama]
command = "wezterm-ollama status --format starship"
when = "command -v wezterm-ollama >/dev/null 2>&1"
format = "[$output]($style) "
style = "#7aa2f7"
shell = ["sh"]
```

When a model is loaded in `/api/ps`, Starship shows `🦙 <model>`. When idle or offline, `status --format starship` prints nothing and exits `0` (pass `--show-idle` or `--show-offline` to display those states).

### CLI Reference

| Command | Description |
|---------|-------------|
| `wezterm-ollama status [--format plain\|ansi\|starship\|json] [--show-idle] [--show-offline] [--refresh]` | Show Ollama server status and loaded model |
| `wezterm-ollama models [--running] [--json] [--refresh]` | List installed or currently running models |
| `wezterm-ollama pick [--target auto\|ghostty-tab\|ghostty-split-right\|ghostty-split-down\|wezterm-tab\|inplace] [--print]` | Pick a model (`fzf` or `select`) and launch `ollama run` |
| `wezterm-ollama chat [model] [--target ...]` | Launch chat (`[model]` -> `$OLLAMA_MODEL` -> running -> first available) |
| `wezterm-ollama sessions [--target ...] [--print]` | Pick a saved session in `WEZTERM_OLLAMA_SESSIONS_DIR` |

**Environment variables:** `OLLAMA_HOST` (default `http://127.0.0.1:11434`), `OLLAMA_MODEL`, `WEZTERM_OLLAMA_CACHE_TTL` (defaults: `15`s status, `30`s models), `WEZTERM_OLLAMA_SESSIONS_DIR` (default `~/.ollama/sessions`), `WEZTERM_OLLAMA_PATH`, `WEZTERM_OLLAMA_ICON` (default `🦙`), `XDG_CACHE_HOME`.

---

## WezTerm Plugin Installation

### From GitHub (Recommended)

```lua
local ollama = wezterm.plugin.require("https://github.com/KevinTCoughlin/wezterm-ollama")
```

### Local Development

```lua
local ollama = wezterm.plugin.require("file:///absolute/path/to/wezterm-ollama")
```

## WezTerm Quick Start

```lua
local wezterm = require("wezterm")
local config = wezterm.config_builder()

-- Load plugin
local ollama = wezterm.plugin.require("https://github.com/KevinTCoughlin/wezterm-ollama")

-- Apply with defaults
ollama.apply_to_config(config)

return config
```

## WezTerm Configuration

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

  -- Saved sessions (see "Saved sessions" below; needs safe_chat)
  save_sessions = false,               -- true: save every chat and bind the session picker
  sessions_dir = "~/.ollama/sessions", -- one JSON file per chat
  max_sessions = 50,                   -- newest kept; older ones are deleted

  -- Keybindings (LEADER + key, set to false to disable)
  keys = {
    select_model = "i",      -- Model selector
    quick_chat = "o",        -- Quick chat with default model
    resume_session = "O",    -- Session picker, LEADER + SHIFT + O (requires save_sessions)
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

## WezTerm Status Bar Integration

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

## Custom Keybindings (WezTerm)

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

## WezTerm Lua API Reference

### Functions

| Function | Description |
|----------|-------------|
| `apply_to_config(config, opts)` | Apply plugin to config with options |
| `get_status_elements(opts)` | Get status bar elements for Ollama |
| `get_datetime_elements(opts)` | Get smart datetime elements |
| `create_model_selector_action(opts)` | Create model selector action |
| `create_quick_chat_action(opts)` | Create quick chat action |
| `create_session_picker_action(opts)` | Create session picker action (needs `save_sessions`) |
| `list_sessions(opts)` | Saved sessions, newest first: `{ id, model, title, updated, messages }` |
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

- [Ollama](https://ollama.ai) installed and running
- `curl` for API requests
- Python 3.8 or later for chat tabs (standard library only), unless
  `safe_chat = false`
- [WezTerm](https://wezterm.org) (for the Lua plugin) and/or [Ghostty 1.4.0+](https://ghostty.org) (for the CLI & shell integration)
- Optional: `fzf` (for fuzzy selection in the CLI; falls back to numbered `select`) and `jq` or `python3` (falls back to POSIX `awk`)

The API checks are synchronous, bounded to one or two seconds, and cached to
avoid running a process on every status update. Set `update_interval` (WezTerm)
or `WEZTERM_OLLAMA_CACHE_TTL` (CLI) higher if the Ollama host is remote or slow.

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
the conversation (a saved one stays saved), and `"""` starts and ends a
multi-line message, as in `ollama run`. It runs on `host` with `OLLAMA_HOST` and `OLLAMA_MODEL` set.
It does not pull models (run `ollama pull` first), and has no `/set`, `/load`
or image input; for those, set `safe_chat = false` to get `ollama run` back,
whose output goes to the terminal unfiltered. Either way, only point `host` at
servers you trust, preferably over `https://`.

### Saved sessions

Off by default. With `save_sessions = true`, every chat tab the plugin opens
is saved in `sessions_dir`, and `LEADER` + `SHIFT` + `O` opens a picker of the
saved chats, most recent first. Each entry shows the chat's first line, its
model and when it was last used.

- **Saved as it goes.** The file is rewritten after your message is sent and
  again after the reply, each time in one step (a temporary file, then a
  rename). Closing the tab, a crash or a reboot loses at most the reply that
  was still arriving; the question it answered is kept and shown as
  unanswered when you resume. A reply you stop with Ctrl-C, or one that ends
  in an error, is not kept, with its question, as in the chat itself.
- **Resuming.** Picking a session opens a tab that shows the earlier turns and
  sends them to the model as context, on the model the chat was saved with.
  New messages go into the same file. `/clear` leaves the saved chat as it is
  and starts a new one.
- **Deleting.** The last entry of the picker, "Delete a saved session...",
  opens the list again; the session picked there is deleted. Or delete the
  file.
- **Where and what.** One file per chat, `<UTC start time>-<random>.json`,
  for example `20261217T224003Z-1a2b3c4d.json`, holding the model name and
  the list of `user` and `assistant` messages. The directory is created with
  the first saved chat, for you only (`0700`), and the files are `0600`.
  `~` in `sessions_dir` is your home as WezTerm reports it, on Windows too,
  where the files get the permissions of the folder they are in. The default
  stays `~/.ollama/sessions`; Ollama itself keeps nothing there.
- **Limits.** The newest `max_sessions` chats (default 50) are kept; starting
  a new one deletes the oldest beyond that. A saved chat is at most 2 MiB;
  past that its oldest turns are dropped from the file, and the chat says so.
  Only files with a session's name are ever listed, pruned or deleted, so
  anything else you keep in that folder is left alone.
- **What is stored is text.** The saved copy is the sanitized text: the
  escape sequences a model sent are not written to disk, and what you typed
  or pasted is cleaned the same way. Chats are stored unencrypted; anyone who
  can read your files can read them.
- **Session files are not trusted.** A file can be edited, or dropped into
  the folder by something else, so it is read as input: only regular files
  (no links, no pipes) of at most 2 MiB with the expected format are loaded,
  anything else is left out of the picker, entries that are not a `user` or
  `assistant` message with text are skipped, and every string is sanitized
  again before it is shown in the picker or the tab. Nothing in a file is
  executed, and a session is opened by its id, never by a path, so a name
  cannot point outside `sessions_dir`.

**With `safe_chat = false` nothing is saved and nothing can be resumed.**
`ollama run` keeps the conversation inside its own process: it has no option
to write a transcript or to start from one, and the plugin does not record
the terminal. Chats started that way leave no session file, and the picker
says that saved sessions need `safe_chat`. Inside `ollama run` you can still
use Ollama's own `/save <name>` and `/load <name>`, which store the
conversation as a model in Ollama, not as a session here.

`list_sessions()` returns what the picker shows, for a picker of your own. To
resume by hand:
`python3 helpers/chat.py --sessions-dir ~/.ollama/sessions --resume <id>`
(`--list-sessions` prints the ids).

## Troubleshooting

### Status shows "off" but Ollama is running

The plugin and CLI default to `127.0.0.1` instead of `localhost` because macOS may resolve `localhost` to IPv6, which Ollama doesn't support for the `/api/ps` endpoint.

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

The plugin and CLI auto-detect common paths. If yours is different, specify it:

```lua
-- WezTerm
ollama.apply_to_config(config, {
  ollama_path = "/path/to/ollama",
})
```

```sh
# CLI
export WEZTERM_OLLAMA_PATH="/path/to/ollama"
```

## License

MIT

## Releases

User-visible changes are recorded in [CHANGELOG.md](CHANGELOG.md). Release tags
follow semantic versioning.

## Contributing

Run `make check` before opening a pull request (runs Lua syntax/unit tests, CLI tests, HTTP tests, and chat tests; needs `lua`, `luac`/`luajit`, `curl`, and `python3`). `make chat` runs only the chat client's tests; set `TEST_SEED` to replay a property-test run. If WezTerm is installed, run `make integration` to load the plugin with its real Lua API, including the session list. `make http` also runs the session picker end to end (save, list, resume, delete) with the real chat helper against the fake server. Issues and PRs are welcome at [GitHub](https://github.com/KevinTCoughlin/wezterm-ollama).
