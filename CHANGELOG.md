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

### Added

- Lua unit tests, a real-WezTerm integration check, and CI.

## 1.0.0 - 2026-01-16

- Initial stable release.
