-- wezterm-ollama: Ollama integration for WezTerm
-- https://github.com/KevinTCoughlin/wezterm-ollama

local wezterm = require("wezterm")
local M = {}

-- The repository root, to find helpers/chat.py. require(), which
-- wezterm.plugin.require uses, passes this file's path as the second chunk
-- argument. WezTerm's Lua has no `debug` library, so wezterm.plugin.list()
-- is the fallback there; debug.getinfo covers plain Lua (the tests).
local function find_repo_dir(source)
  if type(source) ~= "string" and type(debug) == "table" and debug.getinfo then
    source = debug.getinfo(2, "S").source:gsub("^@", "")
  end
  if type(source) == "string" then
    local dir = source:match("^(.*)[/\\]plugin[/\\][^/\\]*$")
    if not dir and source:match("^plugin[/\\][^/\\]*$") then
      dir = "." -- dofile("plugin/init.lua") from the repository root
    end
    if dir then
      return dir
    end
  end
  if type(wezterm.plugin) == "table" and type(wezterm.plugin.list) == "function" then
    local ok, plugins = pcall(wezterm.plugin.list)
    for _, plugin in ipairs(ok and type(plugins) == "table" and plugins or {}) do
      if type(plugin) == "table" and type(plugin.url) == "string" and type(plugin.plugin_dir) == "string"
          and plugin.url:find("wezterm%-ollama") then
        return plugin.plugin_dir
      end
    end
  end
  return nil
end
local repo_dir = find_repo_dir(select(2, ...))

M._VERSION = "1.1.0"
M._LICENSE = "MIT"
M._URL = "https://github.com/KevinTCoughlin/wezterm-ollama"

local detected_ollama_path = nil

local function detect_ollama_path()
  if detected_ollama_path then
    return detected_ollama_path
  end
  local paths = {
    "/opt/homebrew/bin/ollama",
    "/usr/local/bin/ollama",
    "/usr/bin/ollama",
  }
  for _, path in ipairs(paths) do
    local file = io.open(path, "r")
    if file then
      file:close()
      detected_ollama_path = path
      return path
    end
  end
  detected_ollama_path = "ollama"
  return detected_ollama_path
end

local function is_windows()
  return type(wezterm.target_triple) == "string" and wezterm.target_triple:find("windows") ~= nil
end

-- WezTerm started from a desktop or the Dock gets a short PATH, so look in
-- the usual places first. Python from python.org or winget on Windows is
-- "python"; "python3" there is often the Microsoft Store stub.
local detected_python_path = nil
local function detect_python_path()
  if detected_python_path then
    return detected_python_path
  end
  if is_windows() then
    detected_python_path = "python"
    return detected_python_path
  end
  for _, path in ipairs({ "/opt/homebrew/bin/python3", "/usr/local/bin/python3", "/usr/bin/python3" }) do
    local file = io.open(path, "r")
    if file then
      file:close()
      detected_python_path = path
      return path
    end
  end
  detected_python_path = "python3"
  return detected_python_path
end

-- The user's home: wezterm.home_dir on every platform, else HOME, else
-- USERPROFILE (Windows sets no HOME outside Git Bash and the like).
local function home_dir()
  local function usable(home)
    return type(home) == "string" and home ~= "" and home or nil
  end
  return usable(wezterm.home_dir) or usable(os.getenv("HOME")) or usable(os.getenv("USERPROFILE"))
end

local defaults = {
  host = "http://127.0.0.1:11434",
  ollama_path = nil,
  -- Chats run in helpers/chat.py, which shows model output as plain text.
  -- false: run `ollama run`, which passes the model's escape sequences
  -- (OSC 52 clipboard writes, OSC 8 links, titles) to WezTerm.
  safe_chat = true,
  python_path = nil,
  update_interval = 15000,
  cache_ttl = 30,
  default_model = nil,
  -- Save each chat as it goes and offer the saved ones in the session picker.
  -- Needs safe_chat: `ollama run` can neither save nor restore a conversation.
  save_sessions = false,
  sessions_dir = (home_dir() or "") .. "/.ollama/sessions",
  max_sessions = 50, -- the newest are kept; older ones are deleted
  keys = {
    select_model = "i",
    quick_chat = "o",
    resume_session = "O",
  },
  colors = {
    running = "#9ece6a",
    stopped = "#f7768e",
    model = "#7aa2f7",
    loading = "#e0af68",
    separator = "#565f89",
    datetime = "#565f89",
  },
  icon = "🦙",
}

-- Caches, keyed by host, so a bar that shows two hosts (or a helper pointed at
-- another one) does not turn every check into a request.
local state = {
  models = {}, -- host -> { at = os.time(), list = { ... } }
  status = {}, -- host -> { at = os.time(), status = "running"|"stopped", model = name|nil, others = n }
}
local warned_env_host = nil

-- True when `interval` seconds have passed since `since`, or it never ran. A
-- clock that stepped back counts as due too; otherwise the difference stays
-- negative, and the cache "fresh", until the clock catches up.
local function due(since, now, interval)
  return not since or now < since or now - since >= interval
end

-- Text from the Ollama server (model names, parameter sizes) and from saved
-- sessions (titles, model names) ends up in the status bar and in
-- InputSelector labels, and WezTerm reads escape sequences in both. A server,
-- anyone between it and WezTerm on plain http, or an edited session file
-- could otherwise recolour or rewrite the bar, so text with C0/C1 controls,
-- unterminated bidi overrides or invalid UTF-8 is unsafe.
local function unsafe_text(value)
  return not utf8.len(value)
    or value:find("[\0-\31\127]") ~= nil
    or value:find("\194[\128-\159]") ~= nil
    or value:find("\226\128[\170-\174]") ~= nil
    or value:find("\226\129[\166-\169]") ~= nil
end

local function copy_table(value)
  local result = {}
  for key, item in pairs(value) do
    result[key] = type(item) == "table" and copy_table(item) or item
  end
  return result
end

local function normalize_host(host)
  if type(host) ~= "string" or host == "" then
    error("wezterm-ollama: host must be a non-empty HTTP(S) URL")
  end
  if not host:match("^https?://") then
    error("wezterm-ollama: host must use http:// or https://")
  end
  if not host:match("^https?://[^/]") then
    error("wezterm-ollama: host must include a hostname")
  end
  return host:gsub("/+$", "")
end

local function expand_home(path)
  if type(path) ~= "string" then
    return path -- rejected by the sessions_dir check in resolve_opts
  end
  if path == "~" or path:sub(1, 2) == "~/" or path:sub(1, 2) == "~\\" then
    local home = home_dir()
    if not home then
      error("wezterm-ollama: HOME must be set to expand sessions_dir")
    end
    return home .. path:sub(2)
  end
  return path
end

-- Model names reach `ollama run` as an argument, so one starting with "-"
-- would be read as a flag. They are also shown, so they must be safe text.
local function valid_model_name(name)
  return type(name) == "string" and name ~= "" and name:sub(1, 1) ~= "-" and not unsafe_text(name)
end

-- OLLAMA_HOST as the ollama CLI reads it (envconfig.Host): optional quotes,
-- scheme (default http), host (default 127.0.0.1), port (default 11434, or
-- 80/443 when the scheme is given) and path. "0.0.0.0", "gpu-box:11434",
-- ":8080" and "https://ollama.example.com/base" are all accepted.
-- Returns nil when it is unset or empty.
local function host_from_env(value)
  if type(value) ~= "string" then
    return nil
  end
  value = value:match("^%s*(.-)%s*$"):gsub("^[\"']+", ""):gsub("[\"']+$", "")
  value = value:match("^%s*(.-)%s*$")
  if value == "" then
    return nil
  end

  local scheme, rest = value:match("^([%a][%w+.-]*)://(.*)$")
  local default_port = "11434"
  if not scheme then
    scheme, rest = "http", value
  else
    scheme = scheme:lower()
    if scheme == "http" then
      default_port = "80"
    elseif scheme == "https" then
      default_port = "443"
    end
  end

  local hostport, path = rest:match("^([^/?#]*)(.*)$")
  local userinfo = ""
  local before_at, after_at = hostport:match("^(.*)@([^@]*)$")
  if before_at then
    userinfo = before_at .. "@"
    hostport = after_at
  end
  -- net.SplitHostPort: "[v6]:port" or "host:port" with exactly one colon.
  local host, port
  if hostport:sub(1, 1) == "[" then
    -- Doubled brackets ("[[::1]]:8080") are unwrapped too, as the CLI does.
    host, port = hostport:match("^%[+([^%[%]]*)%]+:([^%[%]]*)$")
    if not host then
      host = hostport:match("^%[+([^%[%]]*:[^%[%]]*)%]+$")
      port = ""
    end
  else
    host, port = hostport:match("^([^:%[%]]*):([^:%[%]]*)$")
  end
  if not host then
    -- No port, or not splittable: like the CLI, take an IP address with any
    -- stray brackets trimmed ("[::1", "::1]"), else the whole value.
    port = ""
    local trimmed = hostport:gsub("^[%[%]]+", ""):gsub("[%[%]]+$", "")
    if trimmed:match("^[%x:.]+$") and (trimmed:find(":") or trimmed:match("^%d+%.%d+%.%d+%.%d+$")) then
      host = trimmed
    else
      host = hostport
    end
  end
  if host == "" then
    host = "127.0.0.1"
  end
  if host:find(":") then
    host = "[" .. host .. "]" -- net.JoinHostPort
  end
  local port_number = port:match("^%d+$") and tonumber(port)
  if not port_number or port_number < 1 or port_number > 65535 then
    port = default_port
  else
    port = tostring(port_number)
  end
  return scheme .. "://" .. userinfo .. host .. ":" .. port .. path
end

-- Precedence, highest first: the options passed to the call, the options
-- given to apply_to_config (`base`), OLLAMA_HOST (host only, when neither
-- sets one), then the defaults.
local function resolve_opts(user_opts, base)
  if user_opts ~= nil and type(user_opts) ~= "table" then
    error("wezterm-ollama: options must be a table")
  end

  local opts = copy_table(base or defaults)
  if not base and (user_opts == nil or user_opts.host == nil) then
    local env_host = host_from_env(os.getenv("OLLAMA_HOST"))
    if env_host then
      local ok, normalized = pcall(normalize_host, env_host)
      local raw = tostring(os.getenv("OLLAMA_HOST"))
      if ok then
        opts.host = normalized
      elseif warned_env_host ~= raw then
        -- Helpers called without apply_to_config resolve options on every
        -- status tick; say it once, not every tick.
        warned_env_host = raw
        wezterm.log_error("wezterm-ollama: ignoring OLLAMA_HOST=" .. raw
          .. ": " .. tostring(normalized):gsub("^.-wezterm%-ollama: ", ""))
      end
    end
  end
  for key, value in pairs(user_opts or {}) do
    if type(opts[key]) == "table" and type(value) == "table" then
      for nested_key, nested_value in pairs(value) do
        opts[key][nested_key] = nested_value
      end
    else
      opts[key] = value
    end
  end

  opts.host = normalize_host(opts.host)
  opts.ollama_path = opts.ollama_path or detect_ollama_path()
  opts.python_path = opts.python_path or detect_python_path()
  opts.sessions_dir = expand_home(opts.sessions_dir)

  if type(opts.ollama_path) ~= "string" or opts.ollama_path == "" then
    error("wezterm-ollama: ollama_path must be a non-empty string")
  end
  if type(opts.safe_chat) ~= "boolean" then
    error("wezterm-ollama: safe_chat must be true or false")
  end
  if type(opts.python_path) ~= "string" or opts.python_path == "" then
    error("wezterm-ollama: python_path must be a non-empty string")
  end
  if type(opts.cache_ttl) ~= "number" or not (opts.cache_ttl >= 0 and opts.cache_ttl < math.huge) then
    error("wezterm-ollama: cache_ttl must be a non-negative number")
  end
  if type(opts.update_interval) ~= "number" or not (opts.update_interval >= 0 and opts.update_interval < math.huge) then
    error("wezterm-ollama: update_interval must be a non-negative number")
  end
  if type(opts.keys) ~= "table" or type(opts.colors) ~= "table" then
    error("wezterm-ollama: keys and colors must be tables")
  end
  if opts.default_model ~= nil and not valid_model_name(opts.default_model) then
    error("wezterm-ollama: default_model must be a model name such as \"llama3.2\"")
  end
  if type(opts.sessions_dir) ~= "string" or opts.sessions_dir == ""
      or opts.sessions_dir:sub(1, 1) == "-" then
    error("wezterm-ollama: sessions_dir must be a non-empty path")
  end
  if type(opts.save_sessions) ~= "boolean" then
    error("wezterm-ollama: save_sessions must be true or false")
  end
  if type(opts.max_sessions) ~= "number" or opts.max_sessions < 1 or opts.max_sessions > 1000
      or opts.max_sessions ~= math.floor(opts.max_sessions) then
    error("wezterm-ollama: max_sessions must be a whole number from 1 to 1000")
  end

  return opts
end

local resolved_opts = nil

-- Ollama's /api/tags is a few hundred bytes per model. Anything far larger is
-- not an Ollama answer, and the whole body is held in memory and parsed on the
-- GUI thread, so stop reading it.
local MAX_RESPONSE_BYTES = 8 * 1024 * 1024

local function safe_json_parse(output)
  if type(output) ~= "string" or output == "" then
    return nil
  end
  local ok, result = pcall(wezterm.json_parse, output)
  if not ok or type(result) ~= "table" then
    wezterm.log_error("wezterm-ollama: invalid JSON returned by Ollama")
    return nil
  end
  return result
end

local function request_json(opts, path, timeout_seconds)
  -- run_child_process raises, rather than returning false, when curl cannot
  -- be started. Treat that as an unavailable server too.
  local ok, success, output, stderr = pcall(wezterm.run_child_process, {
    "curl",
    "--fail",
    "--silent",
    "--show-error",
    -- The URL is the configured host, not a pattern: no {a,b} or [1-3] expansion.
    "--globoff",
    "--connect-timeout",
    tostring(timeout_seconds),
    "--max-time",
    tostring(timeout_seconds),
    "--max-filesize",
    tostring(MAX_RESPONSE_BYTES),
    "--",
    opts.host .. path,
  })

  if not ok then
    wezterm.log_error("wezterm-ollama: unable to run curl: " .. tostring(success):match("^[^\n]*"))
    return nil
  end
  if not success then
    if stderr and stderr ~= "" then
      wezterm.log_error("wezterm-ollama: Ollama request failed: " .. stderr:gsub("%s+$", ""))
    end
    return nil
  end
  return safe_json_parse(output)
end

local function extract_model_name(model)
  if type(model.name) == "string" and model.name ~= "" then
    return model.name
  end
  return model.model
end

local function parse_model_info(response)
  if type(response.models) ~= "table" then
    return nil
  end

  local models = {}
  local seen = {}
  for _, model in ipairs(response.models) do
    if type(model) == "table" then
      local name = extract_model_name(model)
      if valid_model_name(name) and not seen[name] then
        seen[name] = true
        local details = type(model.details) == "table" and model.details or {}
        local size = model.size
        if type(size) == "number" and size >= 0 and size < math.huge then
          size = math.floor(size)
        else
          size = 0
        end
        table.insert(models, {
          name = name,
          size = size,
          params = type(details.parameter_size) == "string" and not unsafe_text(details.parameter_size)
            and details.parameter_size or "",
        })
      end
    end
  end
  return models
end

local function parse_running_models(response)
  if type(response.models) ~= "table" then
    return nil
  end

  local models = {}
  local seen = {}
  for _, model in ipairs(response.models) do
    if type(model) == "table" then
      local name = extract_model_name(model)
      if valid_model_name(name) and not seen[name] then
        seen[name] = true
        table.insert(models, name)
      end
    end
  end
  return models
end

local function fetch_models(opts)
  local now = os.time()
  local cached = state.models[opts.host]
  if cached and #cached.list > 0 and not due(cached.at, now, opts.cache_ttl) then
    return cached.list
  end

  local response = request_json(opts, "/api/tags", 2)
  local models = response and parse_model_info(response) or nil
  if not models then
    state.models[opts.host] = nil
    return {}
  end
  state.models[opts.host] = { at = now, list = models }
  return models
end

local function check_server_status(opts)
  local now = os.time()
  local interval_seconds = math.max(1, math.ceil(opts.update_interval / 1000))
  local cached = state.status[opts.host]
  if cached and not due(cached.at, now, interval_seconds) then
    return cached.status, cached.model, cached.others
  end

  local response = request_json(opts, "/api/ps", 1)
  local running = response and parse_running_models(response) or nil
  if not running then
    cached = { at = now, status = "stopped", others = 0 }
  else
    cached = { at = now, status = "running", model = running[1], others = math.max(0, #running - 1) }
  end
  state.status[opts.host] = cached
  return cached.status, cached.model, cached.others
end

local function smart_datetime()
  local date = os.date("*t")
  local hour = date.hour % 12
  if hour == 0 then
    hour = 12
  end
  local ampm = date.hour < 12 and "a" or "p"
  local weekdays = { "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" }
  return string.format("%s %d:%02d%s", weekdays[date.wday], hour, date.min, ampm)
end

-- Drop the ":tag" suffix for display. A colon followed by a "/" is a registry
-- port ("localhost:5000/library/llama3:latest"), not a tag separator.
local function display_name(model)
  return model:match("^(.+):[^:/]*$") or model
end

function M.get_status_elements(user_opts)
  local opts = user_opts and resolve_opts(user_opts, resolved_opts) or resolved_opts or resolve_opts()
  local elements = {}
  local status, model, others = check_server_status(opts)

  table.insert(elements, { Foreground = { Color = opts.colors.model } })
  table.insert(elements, { Text = opts.icon .. " " })
  if status == "running" then
    table.insert(elements, { Foreground = { Color = opts.colors.running } })
    table.insert(elements, { Text = "● " })
    if model then
      table.insert(elements, { Foreground = { Color = opts.colors.model } })
      table.insert(elements, { Text = display_name(model) })
      if others > 0 then
        -- More models loaded at once (OLLAMA_MAX_LOADED_MODELS).
        table.insert(elements, { Foreground = { Color = opts.colors.separator } })
        table.insert(elements, { Text = " +" .. others })
      end
    else
      table.insert(elements, { Foreground = { Color = opts.colors.separator } })
      table.insert(elements, { Text = "idle" })
    end
  else
    table.insert(elements, { Foreground = { Color = opts.colors.stopped } })
    table.insert(elements, { Text = "○ off" })
  end
  return elements
end

function M.get_datetime_elements(user_opts)
  local opts = user_opts and resolve_opts(user_opts, resolved_opts) or resolved_opts or resolve_opts()
  return {
    { Foreground = { Color = opts.colors.separator } },
    { Text = "  │  " },
    { Foreground = { Color = opts.colors.datetime } },
    { Text = smart_datetime() .. "  " },
  }
end

local function format_size(bytes)
  if not bytes or bytes == 0 then
    return ""
  end
  local gb = bytes / (1024 * 1024 * 1024)
  if gb >= 1 then
    return string.format("%.1fGB", gb)
  end
  return string.format("%.0fMB", bytes / (1024 * 1024))
end

local function chat_script()
  return repo_dir and (repo_dir .. "/helpers/chat.py") or nil
end

local function append_session_args(args, opts)
  table.insert(args, "--sessions-dir")
  table.insert(args, opts.sessions_dir)
  table.insert(args, "--max-sessions")
  table.insert(args, string.format("%d", opts.max_sessions))
end

-- A session is named by its id alone, never by a path: the helper joins it to
-- sessions_dir after the same check, so nothing outside that folder is read.
local SESSION_ID_PATTERN = "^" .. ("%d"):rep(8) .. "T" .. ("%d"):rep(6) .. "Z%-" .. ("[0-9a-f]"):rep(8) .. "$"

-- Runs helpers/chat.py for the session picker. Returns success, stdout.
local function run_session_helper(opts, ...)
  local script = chat_script()
  if not script then
    wezterm.log_error("wezterm-ollama: cannot find helpers/chat.py; saved sessions need it")
    return false
  end
  local args = { opts.python_path, "-I", script }
  append_session_args(args, opts)
  for _, arg in ipairs({ ... }) do
    table.insert(args, arg)
  end
  -- run_child_process raises when the program cannot be started.
  local ok, success, output, stderr = pcall(wezterm.run_child_process, args)
  if not ok then
    wezterm.log_error("wezterm-ollama: unable to run " .. opts.python_path .. ": "
      .. tostring(success):match("^[^\n]*"))
    return false
  end
  if not success then
    wezterm.log_error("wezterm-ollama: session helper failed: "
      .. (type(stderr) == "string" and stderr:gsub("%s+$", "") or ""))
    return false
  end
  return true, output
end

-- The saved sessions, newest first: { id, model, title, updated, messages }.
-- The helper reads the files, which are untrusted (anyone can edit one or
-- drop one in), and sanitizes what it reports; every field is checked again
-- here because it goes into InputSelector labels. Returns nil when the
-- helper could not be run.
local function list_sessions(opts)
  local success, output = run_session_helper(opts, "--list-sessions")
  if not success then
    return nil
  end
  local ok, parsed = pcall(wezterm.json_parse, type(output) == "string" and output or "")
  if not ok or type(parsed) ~= "table" or type(parsed.sessions) ~= "table" then
    wezterm.log_error("wezterm-ollama: the session helper returned something that is not a session list")
    return nil
  end
  local sessions = {}
  for _, session in ipairs(parsed.sessions) do
    if #sessions >= opts.max_sessions then
      break
    end
    if type(session) == "table" and type(session.id) == "string" and session.id:match(SESSION_ID_PATTERN)
        and valid_model_name(session.model)
        and type(session.title) == "string" and session.title ~= "" and #session.title <= 400
        and not unsafe_text(session.title) then
      local updated = session.updated
      table.insert(sessions, {
        id = session.id,
        model = session.model,
        title = session.title,
        updated = type(updated) == "string" and #updated <= 40 and not unsafe_text(updated) and updated or "",
        messages = type(session.messages) == "number" and session.messages or 0,
      })
    end
  end
  return sessions
end

-- A chat tab for `model` on the configured host. By default it runs
-- helpers/chat.py, which strips every escape sequence and control character
-- from what the model sends, so a model cannot set the clipboard (OSC 52),
-- plant a link (OSC 8), retitle the tab or fake a paste. WezTerm has no
-- per-pane setting that refuses those. With safe_chat = false it runs
-- `ollama run`, which talks to OLLAMA_HOST, not to the host the plugin lists
-- models from, so the configured host is passed along either way.
--
-- With save_sessions the helper saves the chat in sessions_dir after every
-- message, and `resume` (a session id from list_sessions) reopens one with
-- its history. `ollama run` keeps the conversation inside its own process and
-- has no way to write it out or read one back, so that path saves nothing.
local function run_model_action(opts, model, resume)
  local env = { OLLAMA_HOST = opts.host, OLLAMA_MODEL = model }
  if not opts.safe_chat then
    return wezterm.action.SpawnCommandInNewTab({
      args = { opts.ollama_path, "run", model },
      set_environment_variables = env,
    })
  end
  local script = chat_script()
  if not script then
    return wezterm.action_callback(function(window)
      wezterm.log_error("wezterm-ollama: cannot find helpers/chat.py; set safe_chat = false to use `ollama run`")
      window:toast_notification("Ollama", "Chat helper not found. See the WezTerm debug overlay.", nil, 3000)
    end)
  end
  -- -I: ignore PYTHON* variables, the user site and the current directory.
  local args = { opts.python_path, "-I", script, "--host", opts.host }
  if opts.save_sessions then
    append_session_args(args, opts)
  end
  if resume then
    -- The helper takes the model from the session file, which it validates.
    table.insert(args, "--resume")
    table.insert(args, resume)
  else
    table.insert(args, "--")
    table.insert(args, model)
  end
  return wezterm.action.SpawnCommandInNewTab({ args = args, set_environment_variables = env })
end

local function create_model_selector_action_internal(opts)
  return wezterm.action_callback(function(window, pane)
    local models = fetch_models(opts)
    if #models == 0 then
      window:toast_notification("Ollama", "No models found. Is Ollama running?", nil, 3000)
      return
    end

    local choices = {}
    for _, model in ipairs(models) do
      local label = model.name
      local details = {}
      if model.params ~= "" then
        table.insert(details, model.params)
      end
      if model.size > 0 then
        table.insert(details, format_size(model.size))
      end
      if #details > 0 then
        label = label .. " (" .. table.concat(details, ", ") .. ")"
      end
      table.insert(choices, { id = model.name, label = label })
    end

    window:perform_action(wezterm.action.InputSelector({
      title = opts.icon .. " Select Ollama Model",
      description = "Choose a model to run",
      choices = choices,
      fuzzy = true,
      action = wezterm.action_callback(function(inner_window, inner_pane, id)
        if id then
          inner_window:perform_action(run_model_action(opts, id), inner_pane)
        end
      end),
    }), pane)
  end)
end

local function create_quick_chat_action_internal(opts)
  if not opts.default_model then
    return create_model_selector_action_internal(opts)
  end
  return run_model_action(opts, opts.default_model)
end

local DELETE_CHOICE = "delete"

local function session_choices(sessions)
  local choices = {}
  for _, session in ipairs(sessions) do
    local details = session.model
    if session.updated ~= "" then
      details = details .. ", " .. session.updated
    end
    table.insert(choices, { id = session.id, label = session.title .. "  (" .. details .. ")" })
  end
  return choices
end

local function find_session(sessions, id)
  for _, session in ipairs(sessions) do
    if session.id == id then
      return session
    end
  end
  return nil
end

-- A second selector, opened from the last entry of the picker: the chosen
-- session's file is deleted.
local function delete_session_selector(opts, sessions)
  return wezterm.action.InputSelector({
    title = opts.icon .. " Delete Ollama Session",
    description = "Choose a saved session to delete (Esc to cancel)",
    choices = session_choices(sessions),
    fuzzy = true,
    action = wezterm.action_callback(function(window, _, id)
      local session = id and find_session(sessions, id)
      if not session then
        return
      end
      if run_session_helper(opts, "--delete-session", session.id) then
        window:toast_notification("Ollama", "Deleted: " .. session.title, nil, 3000)
      else
        window:toast_notification("Ollama", "Could not delete the session. See the WezTerm debug overlay.", nil, 3000)
      end
    end),
  })
end

local function create_session_picker_action_internal(opts)
  return wezterm.action_callback(function(window, pane)
    if not opts.save_sessions then
      window:toast_notification("Ollama", "Session persistence not enabled", nil, 3000)
      return
    end
    if not opts.safe_chat then
      window:toast_notification("Ollama", "Saved sessions need safe_chat = true", nil, 3000)
      return
    end

    local sessions = list_sessions(opts)
    if not sessions then
      window:toast_notification("Ollama", "Could not list saved sessions. See the WezTerm debug overlay.", nil, 3000)
      return
    end
    if #sessions == 0 then
      window:toast_notification("Ollama", "No saved sessions found", nil, 3000)
      return
    end

    local choices = session_choices(sessions)
    table.insert(choices, { id = DELETE_CHOICE, label = "Delete a saved session..." })
    window:perform_action(wezterm.action.InputSelector({
      title = opts.icon .. " Resume Ollama Session",
      description = "Choose a session to resume",
      choices = choices,
      fuzzy = true,
      action = wezterm.action_callback(function(inner_window, inner_pane, id)
        if id == DELETE_CHOICE then
          inner_window:perform_action(delete_session_selector(opts, sessions), inner_pane)
          return
        end
        local session = id and find_session(sessions, id)
        if session then
          inner_window:perform_action(run_model_action(opts, session.model, session.id), inner_pane)
        end
      end),
    }), pane)
  end)
end

function M.create_model_selector_action(user_opts)
  return create_model_selector_action_internal(resolve_opts(user_opts, resolved_opts))
end

function M.create_quick_chat_action(user_opts)
  return create_quick_chat_action_internal(resolve_opts(user_opts, resolved_opts))
end

function M.create_session_picker_action(user_opts)
  return create_session_picker_action_internal(resolve_opts(user_opts, resolved_opts))
end

function M.apply_to_config(config, user_opts)
  if type(config) ~= "table" and type(config) ~= "userdata" then
    error("wezterm-ollama: config must be a config builder")
  end
  local opts = resolve_opts(user_opts)
  resolved_opts = opts

  -- The chat helper creates sessions_dir, private to the user, with the
  -- first saved chat.
  if opts.save_sessions and not opts.safe_chat then
    wezterm.log_error("wezterm-ollama: save_sessions needs safe_chat = true; "
      .. "chats run with `ollama run` are not saved and cannot be resumed")
  end

  config.keys = config.keys or {}
  if opts.keys.select_model then
    table.insert(config.keys, {
      key = opts.keys.select_model,
      mods = "LEADER",
      action = create_model_selector_action_internal(opts),
    })
  end
  if opts.keys.quick_chat then
    table.insert(config.keys, {
      key = opts.keys.quick_chat,
      mods = "LEADER",
      action = create_quick_chat_action_internal(opts),
    })
  end
  if opts.save_sessions and opts.keys.resume_session then
    table.insert(config.keys, {
      key = opts.keys.resume_session,
      mods = "LEADER|SHIFT",
      action = create_session_picker_action_internal(opts),
    })
  end
  return opts
end

function M.check_status(user_opts)
  return check_server_status(resolve_opts(user_opts, resolved_opts))
end

function M.fetch_models(user_opts)
  return fetch_models(resolve_opts(user_opts, resolved_opts))
end

function M.list_sessions(user_opts)
  return list_sessions(resolve_opts(user_opts, resolved_opts)) or {}
end

M.smart_datetime = smart_datetime
M.defaults = copy_table(defaults)

return M
