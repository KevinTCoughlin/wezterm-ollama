# Changelog

All notable changes to this project are documented here. The project follows
[Semantic Versioning](https://semver.org/).

## Unreleased

### Fixed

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
