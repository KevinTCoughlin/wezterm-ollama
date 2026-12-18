# Changelog

All notable changes to this project are documented here. The project follows
[Semantic Versioning](https://semver.org/).

## Unreleased

## 1.1.0 - 2026-12-18

### Added

- Saved sessions that work (#5). `save_sessions = true` used to bind a picker
  over a folder nothing wrote to, and "resuming" started a new chat. Now the
  chat client saves each chat in `sessions_dir` after every message, one
  private JSON file per chat, and the picker (`LEADER` + `SHIFT` + `O`) lists
  them most recent first by their first line, reopens one with its history as
  context, or deletes one. New option `max_sessions` (default 50) bounds how
  many are kept, and a saved chat is at most 2 MiB. Saved text is sanitized,
  and session files are read as untrusted input: links, pipes, oversized or
  malformed files are refused, and everything shown from one is sanitized
  again. `list_sessions(opts)` returns the list. Needs `safe_chat`: `ollama
  run` cannot save or restore a conversation, and with `safe_chat = false`
  the picker says so. See "Saved sessions" in the README.
- With more than one model loaded, the status bar shows the first and a count
  of the rest (`🦙 ● llama3.2 +1`). `check_status` returns that count as a
  third value.

### Security

- Chat tabs no longer pass model output to the terminal unfiltered. They run
  `helpers/chat.py`, a streaming client for `/api/chat` that removes escape
  sequences and control characters, so a model or a remote host cannot set
  the clipboard with OSC 52, plant OSC 8 links, change titles, end a bracketed
  paste or make the terminal type answers to queries. WezTerm has no setting
  that refuses these per pane. New options: `safe_chat` (default `true`;
  `false` runs `ollama run` as before) and `python_path`. Chat tabs now need
  Python 3.8 or later.
- Model names and parameter sizes from the server, and session file names, are
  shown in the status bar and in InputSelector labels, and WezTerm interprets
  escape sequences in both. A model name holding C0/C1 controls (ESC, OSC 52,
  CSI), an unterminated bidi override or invalid UTF-8 is now dropped like a
  flag-like name, an unsafe parameter size is left out of the label, and such
  session files are not listed. `default_model` is checked the same way.

### Changed

- **Behaviour change:** the session picker no longer lists arbitrary `*.json`
  files from `sessions_dir` by file name, only chats saved by the plugin, and
  `apply_to_config` no longer runs `mkdir` at startup; the folder is created,
  private, with the first saved chat. `save_sessions` must be a boolean.
- `~` in `sessions_dir`, and its default, use `wezterm.home_dir`, so they
  resolve on Windows, where `HOME` is usually unset.
- **Behaviour change:** when neither the call nor `apply_to_config` sets
  `host`, the plugin uses `OLLAMA_HOST` from WezTerm's environment, like the
  `ollama` CLI, before falling back to `http://127.0.0.1:11434`. An unusable
  value is logged and ignored. `M.defaults.host` is unchanged.

### Fixed

- curl runs with `--globoff`, so a host whose path holds `{}` or `[]` is
  requested as written instead of being expanded into several requests.
- `OLLAMA_HOST` with a stray bracket (`[::1`, `::1]`) is read as the CLI reads
  it, `http://[::1]:11434`, instead of becoming a malformed URL.
- An unusable `OLLAMA_HOST` is logged once rather than on every status tick
  when the helpers are used without `apply_to_config`.
- The status and model caches are kept per host, so a bar that shows two
  hosts no longer sends a request on every tick, and a clock that steps back
  no longer keeps a cached answer until it catches up.

- `create_model_selector_action(opts)`, `create_quick_chat_action(opts)`,
  `create_session_picker_action(opts)`, `get_status_elements(opts)`,
  `get_datetime_elements(opts)`, `check_status(opts)` and `fetch_models(opts)`
  merged `opts` over the defaults, dropping a `host` (or `ollama_path`, `icon`,
  ...) given to `apply_to_config`. They now merge over the `apply_to_config`
  options: call options > `apply_to_config` > `OLLAMA_HOST` > defaults.
- Load the plugin without relying on a hard-coded checkout path.
- Parse Ollama responses as JSON and handle HTTP, timeout, and malformed-response failures.
- Resolve partial options consistently for public action helpers.
- Isolate model and status caches by Ollama host.
- Expand `~` in the session directory and validate unsafe configuration values.
- A missing `curl` no longer raises on every status update and in the model
  selector. It is logged and treated like an unavailable server.
- Show the model name, not the registry host, for models pulled from a
  registry with a port (`localhost:5000/library/llama3:latest`).
- Reject a `host` with no hostname (`http://`) and a `sessions_dir` that is not
  a string, with a clear message.
- `make integration` now fails when the test config does not load.
- Tabs opened by the model selector, quick chat and session picker set
  `OLLAMA_HOST` to the configured `host`. With a non-default host they used to
  list models from that host but run them on the local default server.
- Model names starting with `-` are not passed to `ollama run`, where they
  would be read as flags, and `default_model` is validated.
- Responses over 8 MiB are cut off instead of being read into memory.

### Added

- Lua unit tests, a real-WezTerm integration check, and CI.
- `make http`: the real `curl` against a fake Ollama API, covering HTTP errors,
  error objects, NDJSON, truncated and non-UTF-8 bodies, timeouts and the size
  limit. Part of `make check`; needs `python3`.

## 1.0.0 - 2026-01-16

- Initial stable release.
