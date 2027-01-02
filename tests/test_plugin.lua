local unpack = table.unpack or unpack

local responses = {}
local random_response = nil -- what json_parse returns for "random" (property test)
local session_response = nil -- what json_parse returns for "sessions" (the helper's --list-sessions)
local calls = {}
local errors = {}
local unexpected = {}

local wezterm = {
  action = {},
}

function wezterm.action_callback(callback)
  return callback
end

function wezterm.action.InputSelector(options)
  return { kind = "InputSelector", options = options }
end

function wezterm.action.SpawnCommandInNewTab(options)
  return { kind = "SpawnCommandInNewTab", options = options }
end

function wezterm.run_child_process(command)
  table.insert(calls, command)
  local response = table.remove(responses, 1)
  if not response then
    table.insert(unexpected, table.concat(command, " "))
    error("unexpected process call: " .. table.concat(command, " "))
  end
  if response.raise then
    error(response.raise, 0)
  end
  return unpack(response)
end

function wezterm.json_parse(value)
  if value == "tags" then
    return {
      models = {
        { name = "llama3.2:latest", size = 2147483648, details = { parameter_size = "3B" } },
        { model = "gemma:2b", size = 1073741824, details = {} },
      },
    }
  elseif value == "running" then
    return { models = { { name = "llama3.2:latest" } } }
  elseif value == "idle" then
    return { models = {} }
  elseif value:match("^running:") then
    return { models = { { name = value:sub(#"running:" + 1) } } }
  elseif value == "dash-names" then
    return { models = { { name = "--insecure" }, { name = "", model = "-h" }, { name = "qwen3:8b" } } }
  elseif value == "name-fallback" then
    return {
      models = {
        { name = "", model = "empty-name:1b" },
        { name = 123, model = "num-name:2b" },
        { name = true, model = "bool-name:3b" },
        { name = "\27[31mevil", model = "must-not-fallback:4b" },
      },
    }
  elseif value == "model-sizes" then
    return {
      models = {
        { name = "unknown:latest", size = -1048576 },
        { name = "fractional:latest", size = 1536.75 },
        { name = "overflow:latest", size = math.huge },
      },
    }
  elseif value == "wrong-shape" then
    return { message = "not an Ollama model response" }
  elseif value == "several" then
    return { models = { { name = "llama3.2:latest" }, { name = "gemma:2b" }, { name = "-bad" }, { name = "qwen3:8b" } } }
  elseif value == "hostile" then
    -- What json_parse makes of "\u001b", "\u009b", "\u202e" escapes in a
    -- server's answer, plus raw invalid UTF-8.
    return {
      models = {
        { name = "\27]52;c;cHduZWQ=\7llama:latest" },
        { name = "llama\27[2J:latest", details = { parameter_size = "3B" } },
        { name = "qwen\194\155" .. "31m:8b" },
        { name = "gemma\226\128\174:2b" },
        { name = "bad\255utf8" },
        { name = "phi3:mini", size = 1073741824, details = { parameter_size = "\27[31m3.8B" } },
      },
    }
  elseif value == "random" then
    return random_response
  elseif value == "sessions" then
    return session_response
  end
  error("invalid JSON")
end

function wezterm.log_error(message)
  table.insert(errors, message)
end

package.preload.wezterm = function()
  return wezterm
end

local function enqueue(success, output, stderr)
  table.insert(responses, { success, output, stderr })
end

local function assert_equal(actual, expected, message)
  if actual ~= expected then
    error(string.format("%s: expected %s, got %s", message, tostring(expected), tostring(actual)))
  end
end

-- The plugin reads OLLAMA_HOST. Hide the developer's own and let tests set it.
local fake_env = {}
local real_getenv = os.getenv
function os.getenv(name) -- luacheck: ignore
  if name == "OLLAMA_HOST" then
    return fake_env.OLLAMA_HOST
  end
  return real_getenv(name)
end

local plugin = dofile("plugin/init.lua")

assert_equal(plugin._VERSION, "1.1.0", "version")
assert_equal(plugin.defaults.update_interval, 15000, "default status interval")

local ok, message = pcall(plugin.fetch_models, { host = "file:///etc/passwd" })
assert_equal(ok, false, "invalid host rejected")
assert(message:match("http:// or https://"), "invalid host error should be actionable")

-- A scheme with no hostname used to pass and then query "http:/api/...".
for _, host in ipairs({ "http://", "https:///" }) do
  ok, message = pcall(plugin.apply_to_config, {}, { host = host })
  assert_equal(ok, false, "host without a hostname rejected: " .. host)
  assert(message:match("host must include a hostname"), "hostless URL error should be actionable")
end

-- Wrong types get the validation message, not a raw Lua indexing error.
for _, sessions_dir in ipairs({ 5, false, {} }) do
  ok, message = pcall(plugin.apply_to_config, {}, { sessions_dir = sessions_dir })
  assert_equal(ok, false, "non-string sessions_dir rejected")
  assert(message:match("sessions_dir must be a non%-empty path"),
    "sessions_dir type error should be actionable: " .. tostring(message))
end

enqueue(true, "tags", "")
local models = plugin.fetch_models({
  host = "http://127.0.0.1:11434/",
  cache_ttl = 0,
})
assert_equal(#models, 2, "model count")
assert_equal(models[1].name, "llama3.2:latest", "model name")
assert_equal(models[1].params, "3B", "parameter size")
assert_equal(calls[#calls][#calls[#calls] - 1], "--", "curl option terminator")
assert_equal(calls[#calls][#calls[#calls]], "http://127.0.0.1:11434/api/tags", "normalized URL")

enqueue(false, "", "connection refused\n")
models = plugin.fetch_models({
  host = "http://127.0.0.1:11434",
  cache_ttl = 0,
})
assert_equal(#models, 0, "failed refresh must not return stale models")

enqueue(true, "running", "")
local status, model = plugin.check_status({
  host = "http://127.0.0.2:11434",
  update_interval = 0,
})
assert_equal(status, "running", "running status")
assert_equal(model, "llama3.2:latest", "loaded model")

enqueue(true, "idle", "")
status, model = plugin.check_status({
  host = "http://127.0.0.3:11434",
  update_interval = 0,
})
assert_equal(status, "running", "idle server status")
assert_equal(model, nil, "idle loaded model")

enqueue(false, "", "connection refused\n")
status = plugin.check_status({
  host = "http://127.0.0.4:11434",
  update_interval = 0,
})
assert_equal(status, "stopped", "failed request status")
assert(errors[#errors]:match("connection refused"), "curl failure should be logged")

-- WezTerm raises when the program cannot be started (curl not installed).
table.insert(responses, { raise = "No such file or directory (os error 2)\nstack traceback:\n\t[C]: in ?" })
local missing_curl = { host = "http://127.0.0.6:11434", update_interval = 60000, icon = "L" }
local raised_ok, elements = pcall(plugin.get_status_elements, missing_curl)
assert(raised_ok, "missing curl must not raise from the status bar: " .. tostring(elements))
assert_equal(elements[#elements].Text, "○ off", "missing curl status text")
assert_equal(errors[#errors], "wezterm-ollama: unable to run curl: No such file or directory (os error 2)",
  "missing curl should be logged")
local calls_before = #calls
plugin.get_status_elements(missing_curl)
assert_equal(#calls, calls_before, "missing curl must be retried once per update_interval, not per tick")

table.insert(responses, { raise = "No such file or directory (os error 2)" })
raised_ok, models = pcall(plugin.fetch_models, { host = "http://127.0.0.6:11434", cache_ttl = 0 })
assert(raised_ok, "missing curl must not raise from the model selector: " .. tostring(models))
assert_equal(#models, 0, "missing curl model list")

-- The status bar shows the model without its tag. A registry port is not a tag.
local display_cases = {
  { "llama3.2:latest", "llama3.2" },
  { "hf.co/user/repo-GGUF:Q4_K_M", "hf.co/user/repo-GGUF" },
  { "localhost:5000/library/llama3:latest", "localhost:5000/library/llama3" },
  { "localhost:5000/library/llama3", "localhost:5000/library/llama3" },
  { "no-tag", "no-tag" },
}
for index, case in ipairs(display_cases) do
  enqueue(true, "running:" .. case[1], "")
  elements = plugin.get_status_elements({
    host = "http://127.0.1." .. index .. ":11434",
    update_interval = 0,
  })
  assert_equal(elements[#elements].Text, case[2], "status text for " .. case[1])
end

enqueue(true, "wrong-shape", "")
models = plugin.fetch_models({
  host = "http://127.0.0.5:11434",
  cache_ttl = 0,
})
assert_equal(#models, 0, "wrong response shape")

local action = plugin.create_quick_chat_action({
  default_model = "gemma:2b",
  ollama_path = "/custom/ollama",
  safe_chat = false,
})
assert_equal(action.kind, "SpawnCommandInNewTab", "quick chat action")
assert_equal(table.concat(action.options.args, " "), "/custom/ollama run gemma:2b",
  "safe_chat = false runs ollama run")

-- By default a chat runs helpers/chat.py, which shows the model's output as
-- plain text, on the configured host.
action = plugin.create_quick_chat_action({
  default_model = "gemma:2b",
  host = "http://gpu-box:11434/",
  ollama_path = "/custom/ollama",
  python_path = "/custom/python3",
})
assert_equal(action.kind, "SpawnCommandInNewTab", "safe quick chat action")
assert_equal(table.concat(action.options.args, " "),
  "/custom/python3 -I ./helpers/chat.py --host http://gpu-box:11434 -- gemma:2b", "safe chat command")
assert_equal(action.options.set_environment_variables.OLLAMA_HOST, "http://gpu-box:11434", "safe chat OLLAMA_HOST")
assert_equal(action.options.set_environment_variables.OLLAMA_MODEL, "gemma:2b", "safe chat OLLAMA_MODEL")
assert(io.open(action.options.args[3], "r"), "the chat helper exists at " .. action.options.args[3]):close()
assert_equal(plugin.defaults.safe_chat, true, "safe chat is the default")

-- Under WezTerm, require() passes the file's path; the helper is found from it.
do
  local loaded = assert(loadfile("plugin/init.lua"))("wezterm", "/plugins/wezterm-ollama/plugin/init.lua")
  local chat = loaded.create_quick_chat_action({ default_model = "m", python_path = "/py" })
  assert_equal(chat.options.args[3], "/plugins/wezterm-ollama/helpers/chat.py", "helper found from the chunk path")
  loaded = assert(loadfile("plugin/init.lua"))("wezterm", "C:\\plugins\\wezterm-ollama\\plugin\\init.lua")
  chat = loaded.create_quick_chat_action({ default_model = "m", python_path = "python" })
  assert_equal(chat.options.args[3], "C:\\plugins\\wezterm-ollama/helpers/chat.py", "helper found from a Windows path")

  -- No path and no debug library (WezTerm via dofile): wezterm.plugin.list.
  local saved_debug = debug
  debug = nil -- luacheck: ignore
  wezterm.plugin = { list = function()
    return { { url = "https://github.com/other/thing", plugin_dir = "/p/other" },
             { url = "https://github.com/KevinTCoughlin/wezterm-ollama", plugin_dir = "/p/ollama" } }
  end }
  loaded = dofile("plugin/init.lua")
  chat = loaded.create_quick_chat_action({ default_model = "m", python_path = "/py" })
  assert_equal(chat.options.args[3], "/p/ollama/helpers/chat.py", "helper found through wezterm.plugin.list")

  -- Not found at all: the chat does not fall back to `ollama run`; it says why.
  wezterm.plugin = nil
  loaded = dofile("plugin/init.lua")
  debug = saved_debug -- luacheck: ignore
  chat = loaded.create_quick_chat_action({ default_model = "m" })
  assert_equal(type(chat), "function", "no helper: a callback, not a spawn")
  local errors_before = #errors
  local toasts = {}
  chat({ toast_notification = function(_, title, message) table.insert(toasts, title .. ": " .. message) end })
  assert_equal(#toasts, 1, "no helper: a toast")
  assert(errors[errors_before + 1]:match("cannot find helpers/chat.py"), "no helper: logged")
end
assert(type(plugin.apply_to_config({}, { keys = { select_model = false, quick_chat = false } }).python_path)
  == "string", "a python path is detected")

local config = {}
local options = plugin.apply_to_config(config, {
  keys = { select_model = false, quick_chat = false },
  sessions_dir = "~/.ollama/test-sessions",
})
assert_equal(#config.keys, 0, "disabled default keys")
assert_equal(options.host, "http://127.0.0.1:11434", "default host")
assert_equal(options.sessions_dir, os.getenv("HOME") .. "/.ollama/test-sessions", "home expansion")

-- A stand-in window that records toasts and the actions it is asked to perform.
local function fake_window()
  local window = { toasts = {}, performed = {} }
  function window:toast_notification(title, message)
    table.insert(self.toasts, title .. ": " .. message)
  end
  function window:perform_action(performed_action, pane)
    table.insert(self.performed, { action = performed_action, pane = pane })
  end
  return window
end

-- Option validation reports what is wrong instead of a Lua error later.
local invalid_options = {
  { "not a table", "options must be a table" },
  { { cache_ttl = -1 }, "cache_ttl must be a non%-negative number" },
  { { cache_ttl = 0 / 0 }, "cache_ttl must be a non%-negative number" },
  { { cache_ttl = math.huge }, "cache_ttl must be a non%-negative number" },
  { { cache_ttl = "30" }, "cache_ttl must be a non%-negative number" },
  { { update_interval = -5 }, "update_interval must be a non%-negative number" },
  { { update_interval = 0 / 0 }, "update_interval must be a non%-negative number" },
  { { update_interval = math.huge }, "update_interval must be a non%-negative number" },
  { { keys = "i" }, "keys and colors must be tables" },
  { { colors = false }, "keys and colors must be tables" },
  { { ollama_path = "" }, "ollama_path must be a non%-empty string" },
  { { safe_chat = "yes" }, "safe_chat must be true or false" },
  { { safe_chat = 0 }, "safe_chat must be true or false" },
  { { python_path = "" }, "python_path must be a non%-empty string" },
  { { python_path = 3 }, "python_path must be a non%-empty string" },
  { { sessions_dir = "-rf" }, "sessions_dir must be a non%-empty path" },
  { { save_sessions = "yes" }, "save_sessions must be true or false" },
  { { max_sessions = 0 }, "max_sessions must be a whole number from 1 to 1000" },
  { { max_sessions = 2.5 }, "max_sessions must be a whole number from 1 to 1000" },
  { { max_sessions = 1001 }, "max_sessions must be a whole number from 1 to 1000" },
  { { max_sessions = "50" }, "max_sessions must be a whole number from 1 to 1000" },
  { { host = 11434 }, "host must be a non%-empty HTTP%(S%) URL" },
}
for _, case in ipairs(invalid_options) do
  ok, message = pcall(plugin.apply_to_config, {}, case[1])
  assert_equal(ok, false, "invalid options rejected: " .. case[2])
  assert(tostring(message):match(case[2]), "error for " .. case[2] .. ": " .. tostring(message))
end
ok, message = pcall(plugin.apply_to_config, nil)
assert_equal(ok, false, "a missing config is rejected")
assert(message:match("config must be a config builder"), "config error should be actionable")

-- Nested tables merge over the defaults rather than replacing them.
options = plugin.apply_to_config({}, { colors = { running = "#000000" }, sessions_dir = "/tmp/s" })
assert_equal(options.colors.running, "#000000", "overridden color")
assert_equal(options.colors.stopped, plugin.defaults.colors.stopped, "colors not overridden keep defaults")
assert_equal(plugin.defaults.colors.running, "#9ece6a", "defaults are not mutated by options")

-- The model list is cached per host for cache_ttl seconds.
enqueue(true, "tags", "")
local cached_opts = { host = "http://127.0.2.1:11434", cache_ttl = 3600 }
assert_equal(#plugin.fetch_models(cached_opts), 2, "first fetch")
calls_before = #calls
assert_equal(#plugin.fetch_models(cached_opts), 2, "cached fetch")
assert_equal(#calls, calls_before, "a fresh cache does not call curl")
enqueue(true, "tags", "")
plugin.fetch_models({ host = "http://127.0.2.2:11434", cache_ttl = 3600 })
assert_equal(#calls, calls_before + 1, "another host is fetched, not served from the cache")

-- Server status is checked at most once per update_interval, per host.
enqueue(true, "running", "")
local status_opts = { host = "http://127.0.2.3:11434", update_interval = 60000 }
assert_equal(plugin.check_status(status_opts), "running", "first status check")
calls_before = #calls
assert_equal(plugin.check_status(status_opts), "running", "status within the interval")
assert_equal(#calls, calls_before, "status within the interval does not call curl")

-- An idle server shows "idle" in the status bar.
enqueue(true, "idle", "")
elements = plugin.get_status_elements({ host = "http://127.0.2.4:11434", update_interval = 0 })
assert_equal(elements[#elements].Text, "idle", "idle status text")

-- Invalid JSON from the server reads as stopped, and is logged.
enqueue(true, "{not json", "")
status = plugin.check_status({ host = "http://127.0.2.5:11434", update_interval = 0 })
assert_equal(status, "stopped", "invalid JSON status")
assert_equal(errors[#errors], "wezterm-ollama: invalid JSON returned by Ollama", "invalid JSON logged")

-- The clock reads like "Mon 9:05a".
local clock = plugin.smart_datetime()
assert(clock:match("^%u%l%l 1?%d:%d%d[ap]$"), "smart_datetime format: " .. clock)
elements = plugin.get_datetime_elements({})
assert_equal(elements[#elements].Text, clock .. "  ", "datetime element text")

-- Model selector: labels carry size and parameters, and choosing one opens it.
enqueue(true, "tags", "")
local selector = plugin.create_model_selector_action({
  host = "http://127.0.2.6:11434",
  cache_ttl = 0,
  ollama_path = "/opt/ollama",
  python_path = "/opt/python3",
})
local window = fake_window()
selector(window, "pane-1")
local picker = window.performed[1].action
assert_equal(picker.kind, "InputSelector", "selector opens an InputSelector")
assert_equal(window.performed[1].pane, "pane-1", "selector runs in the calling pane")
assert_equal(picker.options.choices[1].label, "llama3.2:latest (3B, 2.0GB)", "label with params and size")
assert_equal(picker.options.choices[2].label, "gemma:2b (1.0GB)", "label without params")
assert_equal(picker.options.choices[2].id, "gemma:2b", "choice id is the model name")

local inner = fake_window()
picker.options.action(inner, "pane-2", nil)
assert_equal(#inner.performed, 0, "cancelling the selector does nothing")
picker.options.action(inner, "pane-2", "gemma:2b")
local spawned = inner.performed[1].action
assert_equal(spawned.kind, "SpawnCommandInNewTab", "choosing a model opens a tab")
assert_equal(table.concat(spawned.options.args, " "),
  "/opt/python3 -I ./helpers/chat.py --host http://127.0.2.6:11434 -- gemma:2b", "tab runs the model")
assert_equal(spawned.options.set_environment_variables.OLLAMA_MODEL, "gemma:2b", "tab gets OLLAMA_MODEL")

enqueue(false, "", "connection refused\n")
window = fake_window()
plugin.create_model_selector_action({ host = "http://127.0.2.7:11434", cache_ttl = 0 })(window, "pane")
assert_equal(window.toasts[1], "Ollama: No models found. Is Ollama running?", "no models toast")
assert_equal(#window.performed, 0, "no selector without models")

-- Model sizes are whole byte counts, with invalid values treated as unknown.
enqueue(true, "model-sizes", "")
models = plugin.fetch_models({ host = "http://127.0.2.7:11434", cache_ttl = 0 })
assert_equal(models[1].size, 0, "negative model size is unknown")
assert_equal(models[2].size, 1536, "fractional model size is truncated to whole bytes")
assert_equal(models[3].size, 0, "infinite model size is unknown")

-- Quick chat with no default model falls back to the selector.
local quick = plugin.create_quick_chat_action({ host = "http://127.0.2.8:11434" })
assert_equal(type(quick), "function", "quick chat without a default model is the selector")

-- Sessions.
window = fake_window()
plugin.create_session_picker_action({})(window, "pane")
assert_equal(window.toasts[1], "Ollama: Session persistence not enabled", "sessions disabled toast")

-- The picker asks helpers/chat.py for the sessions: it reads and checks the
-- files, and reports id, model, title and time, newest first.
local function session_id(day, suffix)
  return string.format("202612%02dT101500Z-%s", day, suffix or "0a1b2c3d")
end
local function saved(day, model, title)
  return { id = session_id(day), model = model or "llama3.2:latest", title = title or ("question " .. day),
    updated = string.format("2026-12-%02d 10:15", day), messages = 2 }
end
local session_opts = { save_sessions = true, sessions_dir = "/s", python_path = "/py", max_sessions = 20 }

session_response = { sessions = {} }
for day = 25, 1, -1 do
  table.insert(session_response.sessions, saved(day))
end
enqueue(true, "sessions", "")
window = fake_window()
plugin.create_session_picker_action(session_opts)(window, "pane")
assert_equal(table.concat(calls[#calls], " "),
  "/py -I ./helpers/chat.py --sessions-dir /s --max-sessions 20 --list-sessions", "sessions listed by the helper")
local session_choices = window.performed[1].action.options.choices
assert_equal(#session_choices, 21, "at most max_sessions sessions are offered, plus the delete entry")
assert_equal(session_choices[1].label, "question 25  (llama3.2:latest, 2026-12-25 10:15)", "latest session first")
assert_equal(session_choices[1].id, session_id(25), "a session is chosen by id, not by path")
assert_equal(session_choices[21].label, "Delete a saved session...", "the last entry deletes")

-- Resuming runs the helper with the session's id; it restores the history.
inner = fake_window()
window.performed[1].action.options.action(inner, "pane", session_choices[1].id, session_choices[1].label)
local resume = inner.performed[1].action.options
assert_equal(table.concat(resume.args, " "), "/py -I ./helpers/chat.py --host http://127.0.0.1:11434 "
  .. "--sessions-dir /s --max-sessions 20 --resume " .. session_id(25), "resume command")
assert_equal(resume.set_environment_variables.OLLAMA_MODEL, "llama3.2:latest", "resume sets the session's model")

-- An id that was not offered (or no choice at all) opens nothing.
inner = fake_window()
window.performed[1].action.options.action(inner, "pane", "../../etc/passwd", "x")
window.performed[1].action.options.action(inner, "pane", session_id(26), "x")
window.performed[1].action.options.action(inner, "pane", nil, nil)
assert_equal(#inner.performed, 0, "only listed sessions can be resumed")

-- The delete entry opens a second selector; choosing there deletes the file.
inner = fake_window()
window.performed[1].action.options.action(inner, "pane", "delete", "Delete a saved session...")
local delete_selector = inner.performed[1].action
assert_equal(delete_selector.kind, "InputSelector", "delete opens a selector")
assert_equal(delete_selector.options.title, "🦙 Delete Ollama Session", "delete selector title")
assert_equal(#delete_selector.options.choices, 20, "the delete selector lists the sessions only")
enqueue(true, "", "")
local deleting = fake_window()
delete_selector.options.action(deleting, "pane", session_id(24), "x")
assert_equal(table.concat(calls[#calls], " "),
  "/py -I ./helpers/chat.py --sessions-dir /s --max-sessions 20 --delete-session " .. session_id(24),
  "the helper deletes the chosen session")
assert_equal(deleting.toasts[1], "Ollama: Deleted: question 24", "deletion is confirmed")
enqueue(false, "", "cannot delete the session: there is no such session\n")
delete_selector.options.action(deleting, "pane", session_id(23), "x")
assert(deleting.toasts[2]:match("Could not delete"), "a failed deletion is reported")
assert(errors[#errors]:match("no such session"), "a failed deletion is logged")
calls_before = #calls
delete_selector.options.action(deleting, "pane", "../x", "x")
delete_selector.options.action(deleting, "pane", nil, nil)
assert_equal(#calls, calls_before, "nothing is deleted for an id that was not offered")

-- No sessions, a helper that fails, one that cannot be started, and output
-- that is not a session list.
session_response = { sessions = {} }
enqueue(true, "sessions", "")
window = fake_window()
plugin.create_session_picker_action(session_opts)(window, "pane")
assert_equal(window.toasts[1], "Ollama: No saved sessions found", "no sessions toast")
for _, failure in ipairs({
  { false, "", "Traceback\n" },
  { raise = "No such file or directory (os error 2)" },
  { true, "not json", "" },
  { true, "wrong-shape", "" },
}) do
  table.insert(responses, failure)
  window = fake_window()
  local errors_before = #errors
  plugin.create_session_picker_action(session_opts)(window, "pane")
  assert(window.toasts[1]:match("Could not list saved sessions"), "listing failure toast")
  assert_equal(#window.performed, 0, "no picker when listing fails")
  assert_equal(#errors, errors_before + 1, "listing failure logged")
end

-- `ollama run` cannot save or restore a conversation: no picker, and say so.
window = fake_window()
plugin.create_session_picker_action({ save_sessions = true, safe_chat = false })(window, "pane")
assert_equal(window.toasts[1], "Ollama: Saved sessions need safe_chat = true", "sessions need the chat helper")
do
  local errors_before = #errors
  dofile("plugin/init.lua").apply_to_config({}, { save_sessions = true, safe_chat = false })
  assert(errors[errors_before + 1]:match("save_sessions needs safe_chat = true"), "the combination is logged")
  local unsaved = plugin.create_quick_chat_action({ save_sessions = true, safe_chat = false, default_model = "m",
    ollama_path = "/o" })
  assert_equal(table.concat(unsaved.options.args, " "), "/o run m", "ollama run gets no session options")
end

-- With save_sessions, chats are started with the sessions directory; the
-- helper creates it (private) and saves as the chat goes. No process is run
-- at config time.
calls_before = #calls
config = {}
dofile("plugin/init.lua").apply_to_config(config, { save_sessions = true, sessions_dir = "/s", python_path = "/py",
  default_model = "gemma:2b", max_sessions = 7 })
assert_equal(#calls, calls_before, "apply_to_config runs nothing for sessions")
assert_equal(#config.keys, 3, "selector, quick chat and session keys bound")
assert_equal(config.keys[3].mods, "LEADER|SHIFT", "session picker binding")
plugin.apply_to_config({}, { save_sessions = true, sessions_dir = "/s" })
assert_equal(table.concat(config.keys[2].action.options.args, " "),
  "/py -I ./helpers/chat.py --host http://127.0.0.1:11434 --sessions-dir /s --max-sessions 7 -- gemma:2b",
  "a chat with sessions on saves to sessions_dir")
assert_equal(plugin.defaults.max_sessions, 50, "default session limit")
assert_equal(plugin.defaults.save_sessions, false, "sessions are opt-in")

-- list_sessions is public, for custom pickers.
session_response = { sessions = { saved(3), saved(2, "gemma:2b", "second") } }
enqueue(true, "sessions", "")
local listed = plugin.list_sessions(session_opts)
assert_equal(#listed, 2, "list_sessions returns the sessions")
assert_equal(listed[2].model .. "|" .. listed[2].title .. "|" .. listed[2].id, "gemma:2b|second|" .. session_id(2),
  "list_sessions fields")
enqueue(false, "", "")
assert_equal(#plugin.list_sessions(session_opts), 0, "list_sessions is empty when the helper fails")

-- wezterm.home_dir is the home on every platform (Windows has no HOME).
do
  wezterm.home_dir = "C:\\Users\\k"
  local windows = dofile("plugin/init.lua")
  assert_equal(windows.defaults.sessions_dir, "C:\\Users\\k/.ollama/sessions", "default sessions_dir from home_dir")
  local expanded = windows.apply_to_config({}, { sessions_dir = "~\\chats" })
  assert_equal(expanded.sessions_dir, "C:\\Users\\k\\chats", "~ expands to home_dir")
  wezterm.home_dir = nil
end

-- Functions built after apply_to_config use its options.
local applied = plugin.create_quick_chat_action()
assert_equal(type(applied), "function", "quick chat built from applied options")

-- `ollama run` reads OLLAMA_HOST, so a tab opened from a model listed on a
-- non-default host must run against that host, not the local default.
enqueue(true, "tags", "")
local remote_opts = { host = "http://gpu-box:11434/", cache_ttl = 0, ollama_path = "/opt/ollama" }
window = fake_window()
plugin.create_model_selector_action(remote_opts)(window, "pane")
inner = fake_window()
window.performed[1].action.options.action(inner, "pane", "gemma:2b")
assert_equal(inner.performed[1].action.options.set_environment_variables.OLLAMA_HOST, "http://gpu-box:11434",
  "selector tab runs against the configured host")
local remote_quick = plugin.create_quick_chat_action({ host = "http://gpu-box:11434", default_model = "gemma:2b" })
assert_equal(remote_quick.options.set_environment_variables.OLLAMA_HOST, "http://gpu-box:11434",
  "quick chat tab runs against the configured host")
assert_equal(remote_quick.options.set_environment_variables.OLLAMA_MODEL, "gemma:2b", "quick chat OLLAMA_MODEL")

-- A model name is an argument to `ollama run`: one starting with "-" would be
-- read as a flag, so it is dropped from the server's list and rejected as a default.
enqueue(true, "dash-names", "")
models = plugin.fetch_models({ host = "http://127.0.2.9:11434", cache_ttl = 0 })
assert_equal(#models, 1, "model names starting with - are dropped")
assert_equal(models[1].name, "qwen3:8b", "the valid model is kept")
for _, bad_model in ipairs({ "--verbose", "", 5 }) do
  ok, message = pcall(plugin.create_quick_chat_action, { default_model = bad_model })
  assert_equal(ok, false, "invalid default_model rejected: " .. tostring(bad_model))
  assert(tostring(message):match("default_model must be a model name"), "default_model error: " .. tostring(message))
end
session_response = { sessions = { saved(1, "-x"), saved(2, "--verbose") } }
enqueue(true, "sessions", "")
window = fake_window()
plugin.create_session_picker_action(session_opts)(window, "pane")
assert_equal(window.toasts[1], "Ollama: No saved sessions found", "sessions with a flag-like model are not offered")

-- Responses are bounded in size as well as time.
enqueue(true, "idle", "")
plugin.check_status({ host = "http://127.0.2.10:11434", update_interval = 0 })
local bounded = table.concat(calls[#calls], " ")
assert(bounded:match("%-%-max%-filesize %d+"), "curl bounds the response size: " .. bounded)

-- Option precedence: the options passed to a call, then the options given to
-- apply_to_config, then OLLAMA_HOST (host only), then the defaults.
do
  local fresh = dofile("plugin/init.lua")
  fresh.apply_to_config({}, {
    host = "http://cfg-box:11434/", ollama_path = "/cfg/ollama", python_path = "/cfg/python", icon = "L",
    colors = { model = "#000001" }, keys = { select_model = false, quick_chat = false },
  })

  -- Helpers given only some options keep the configured host, path and icon.
  local chat = fresh.create_quick_chat_action({ default_model = "gemma:2b" })
  assert_equal(chat.options.set_environment_variables.OLLAMA_HOST, "http://cfg-box:11434",
    "quick chat keeps the apply_to_config host")
  assert_equal(chat.options.args[1], "/cfg/python", "quick chat keeps the apply_to_config python_path")
  chat = fresh.create_quick_chat_action({ default_model = "gemma:2b", safe_chat = false })
  assert_equal(chat.options.args[1], "/cfg/ollama", "quick chat keeps the apply_to_config ollama_path")

  enqueue(true, "tags", "")
  local picker_window = fake_window()
  fresh.create_model_selector_action({ cache_ttl = 0 })(picker_window, "pane")
  assert_equal(calls[#calls][#calls[#calls]], "http://cfg-box:11434/api/tags", "selector lists the configured host")
  local selector_action = picker_window.performed[1].action
  assert_equal(selector_action.options.title, "L Select Ollama Model", "selector keeps the configured icon")
  local picked = fake_window()
  selector_action.options.action(picked, "pane", "gemma:2b")
  assert_equal(picked.performed[1].action.options.set_environment_variables.OLLAMA_HOST, "http://cfg-box:11434",
    "selector tab runs on the configured host")

  session_response = { sessions = { saved(1, "gemma:2b") } }
  enqueue(true, "sessions", "")
  local session_window = fake_window()
  fresh.create_session_picker_action({ save_sessions = true, sessions_dir = "/s" })(session_window, "pane")
  assert_equal(calls[#calls][1], "/cfg/python", "session picker keeps the apply_to_config python_path")
  local resumed = fake_window()
  session_window.performed[1].action.options.action(resumed, "pane", session_id(1), "x")
  assert_equal(resumed.performed[1].action.options.set_environment_variables.OLLAMA_HOST, "http://cfg-box:11434",
    "session picker keeps the configured host")
  assert_equal(resumed.performed[1].action.options.args[5], "http://cfg-box:11434", "resume runs on the configured host")

  enqueue(true, "running", "")
  fresh.check_status({ update_interval = 0 })
  assert_equal(calls[#calls][#calls[#calls]], "http://cfg-box:11434/api/ps", "check_status uses the configured host")
  enqueue(true, "tags", "")
  fresh.fetch_models({ cache_ttl = 0 })
  assert_equal(calls[#calls][#calls[#calls]], "http://cfg-box:11434/api/tags", "fetch_models uses the configured host")
  -- Served from the status cache for the configured host: no new request.
  local calls_before_status = #calls
  local status_elements = fresh.get_status_elements({ update_interval = 60000, colors = { running = "#000002" } })
  assert_equal(#calls, calls_before_status, "status reuses the configured host's cached check")
  assert_equal(status_elements[1].Foreground.Color, "#000001", "nested options merge over the configured ones")
  assert_equal(status_elements[2].Text, "L ", "status keeps the configured icon")
  assert_equal(status_elements[3].Foreground.Color, "#000002", "per-call nested option wins")

  -- Options passed to the call win over apply_to_config.
  chat = fresh.create_quick_chat_action({ host = "http://call-box:1", default_model = "gemma:2b",
    ollama_path = "/call/ollama", safe_chat = false })
  assert_equal(chat.options.set_environment_variables.OLLAMA_HOST, "http://call-box:1", "per-call host wins")
  assert_equal(chat.options.args[1], "/call/ollama", "per-call ollama_path wins")
  chat = fresh.create_quick_chat_action({ default_model = "gemma:2b", python_path = "/call/python" })
  assert_equal(chat.options.args[1], "/call/python", "per-call python_path wins")

  -- OLLAMA_HOST is used when neither the call nor apply_to_config sets host.
  fake_env.OLLAMA_HOST = "gpu-box"
  local env_plugin = dofile("plugin/init.lua")
  chat = env_plugin.create_quick_chat_action({ default_model = "gemma:2b" })
  assert_equal(chat.options.set_environment_variables.OLLAMA_HOST, "http://gpu-box:11434",
    "OLLAMA_HOST replaces the default host")
  local applied_env = env_plugin.apply_to_config({}, { keys = { select_model = false, quick_chat = false } })
  assert_equal(applied_env.host, "http://gpu-box:11434", "apply_to_config without host uses OLLAMA_HOST")
  assert_equal(env_plugin.defaults.host, "http://127.0.0.1:11434", "the published defaults are unchanged")
  chat = env_plugin.create_quick_chat_action({ default_model = "gemma:2b" })
  assert_equal(chat.options.set_environment_variables.OLLAMA_HOST, "http://gpu-box:11434",
    "helpers after apply_to_config keep the OLLAMA_HOST host")
  env_plugin.apply_to_config({}, { host = "http://cfg-box:11434" })
  chat = env_plugin.create_quick_chat_action({ default_model = "gemma:2b" })
  assert_equal(chat.options.set_environment_variables.OLLAMA_HOST, "http://cfg-box:11434",
    "an apply_to_config host wins over OLLAMA_HOST")
  chat = env_plugin.create_quick_chat_action({ host = "http://call-box:1", default_model = "gemma:2b" })
  assert_equal(chat.options.set_environment_variables.OLLAMA_HOST, "http://call-box:1",
    "a per-call host wins over OLLAMA_HOST")
  enqueue(true, "running", "")
  dofile("plugin/init.lua").check_status({ update_interval = 0 })
  assert_equal(calls[#calls][#calls[#calls]], "http://gpu-box:11434/api/ps", "status checks use OLLAMA_HOST")

  -- OLLAMA_HOST forms, read like the ollama CLI does.
  local env_cases = {
    { "gpu-box:11500", "http://gpu-box:11500" },
    { "0.0.0.0", "http://0.0.0.0:11434" },
    { ":8080", "http://127.0.0.1:8080" },
    { "  \"gpu-box:1\"  ", "http://gpu-box:1" },
    { "http://gpu-box", "http://gpu-box:80" },
    { "https://ollama.example.com/base/", "https://ollama.example.com:443/base" },
    { "https://ollama.example.com:8443", "https://ollama.example.com:8443" },
    { "[::1]:9000", "http://[::1]:9000" },
    { "[[::1]]:8080", "http://[::1]:8080" },
    { "[[::1]]", "http://[::1]:11434" },
    { "http://[[::1]]:8080", "http://[::1]:8080" },
    { "[[]]:8080", "http://127.0.0.1:8080" },
    { "::1", "http://[::1]:11434" },
    { "gpu-box:notaport", "http://gpu-box:11434" },
    { "", "http://127.0.0.1:11434" },
  }
  for _, case in ipairs(env_cases) do
    fake_env.OLLAMA_HOST = case[1]
    chat = dofile("plugin/init.lua").create_quick_chat_action({ default_model = "gemma:2b" })
    assert_equal(chat.options.set_environment_variables.OLLAMA_HOST, case[2], "OLLAMA_HOST=" .. case[1])
  end

  -- An OLLAMA_HOST the plugin cannot use is logged and ignored.
  fake_env.OLLAMA_HOST = "unix:///run/ollama.sock"
  local errors_before = #errors
  chat = dofile("plugin/init.lua").create_quick_chat_action({ default_model = "gemma:2b" })
  assert_equal(chat.options.set_environment_variables.OLLAMA_HOST, "http://127.0.0.1:11434",
    "unusable OLLAMA_HOST falls back to the default")
  assert_equal(#errors, errors_before + 1, "unusable OLLAMA_HOST is logged")
  assert(errors[#errors]:match("ignoring OLLAMA_HOST=unix:///run/ollama.sock: host must use http"),
    "OLLAMA_HOST error: " .. errors[#errors])
  fake_env.OLLAMA_HOST = nil
end

-- Several loaded models: the first is named, the rest counted.
do
  enqueue(true, "several", "")
  local several = plugin.get_status_elements({ host = "http://127.0.3.9:11434", update_interval = 0 })
  assert_equal(several[#several - 2].Text, "llama3.2", "first loaded model named")
  assert_equal(several[#several].Text, " +2", "other loaded models counted, invalid names skipped")
  local _, first_model, others = plugin.check_status({ host = "http://127.0.3.9:11434", update_interval = 60000 })
  assert_equal(first_model, "llama3.2:latest", "check_status still returns the first model")
  assert_equal(others, 2, "check_status returns how many more are loaded")
end

-- Escape sequences in what the server returns (security). Model names and
-- parameter sizes reach the status bar and the selector's labels, and WezTerm
-- interprets escapes in both: OSC 52 would write the clipboard, CSI could
-- recolour or rewrite the bar. Unsafe names are dropped, unsafe details blanked.
local function is_safe(text)
  return utf8.len(text) ~= nil and not text:find("[\0-\31\127]") and not text:find("\194[\128-\159]")
    and not text:find("\226\128[\170-\174]") and not text:find("\226\129[\166-\169]")
end
do
  enqueue(true, "hostile", "")
  local hostile_window = fake_window()
  plugin.create_model_selector_action({ host = "http://127.0.3.1:11434", cache_ttl = 0 })(hostile_window, "pane")
  local hostile_choices = hostile_window.performed[1].action.options.choices
  assert_equal(#hostile_choices, 1, "only the safe model name is offered")
  assert_equal(hostile_choices[1].id, "phi3:mini", "safe model kept")
  assert_equal(hostile_choices[1].label, "phi3:mini (1.0GB)", "unsafe parameter size is blanked")

  enqueue(true, "hostile", "")
  local hostile_status = plugin.get_status_elements({ host = "http://127.0.3.2:11434", update_interval = 0 })
  for _, element in ipairs(hostile_status) do
    if element.Text then
      assert(is_safe(element.Text), string.format("status text must be safe: %q", element.Text))
    end
  end
  assert_equal(hostile_status[#hostile_status].Text, "phi3", "status shows the first safe running model")

  -- A session file is untrusted, and so is what the helper reports from
  -- it: titles, model names, ids and times are all checked before display.
  session_response = { sessions = {
    saved(9, nil, "\27]52;c;eA==\7title"),
    saved(8, "llama\27[2J:latest"),
    saved(7, nil, "bidi \226\128\174 title"),
    saved(6, nil, "bad\255utf8"),
    saved(5, nil, "two\nlines"),
    saved(4, nil, ("x"):rep(401)),
    saved(3, nil, ""),
    { id = "../../../etc/passwd", model = "m", title = "traversal", updated = "", messages = 1 },
    { id = session_id(2):upper(), model = "m", title = "upper", updated = "", messages = 1 },
    { id = session_id(2) .. "/..", model = "m", title = "suffix", updated = "", messages = 1 },
    { id = 5, model = "m", title = "number id" },
    { id = session_id(2), model = "m", title = 5 },
    "not a table",
    { id = session_id(1), model = "qwen3:8b", title = "safe", updated = "\27[31m2026", messages = "many" },
  } }
  enqueue(true, "sessions", "")
  local session_window = fake_window()
  plugin.create_session_picker_action(session_opts)(session_window, "pane")
  local session_list = session_window.performed[1].action.options.choices
  assert_equal(#session_list, 2, "unsafe sessions are not listed")
  assert_equal(session_list[1].label, "safe  (qwen3:8b)", "the safe session is listed, its unsafe time left out")
  assert_equal(session_list[1].id, session_id(1), "the safe session's id")

  ok, message = pcall(plugin.create_quick_chat_action, { default_model = "llama\27[31m" })
  assert_equal(ok, false, "a default_model with escapes is rejected")
end

-- curl must take the host literally: no {a,b} or [1-3] URL globbing.
do
  enqueue(true, "idle", "")
  plugin.check_status({ host = "http://127.0.3.3:11434", update_interval = 0 })
  local argv = " " .. table.concat(calls[#calls], " ") .. " "
  assert(argv:find(" --globoff ", 1, true), "curl runs with --globoff: " .. argv)
end

-- Status and model caches are per host: a bar showing two hosts, or a helper
-- pointed at another host, must not make every check a request.
do
  local host_a = { host = "http://127.0.3.4:11434", update_interval = 60000, cache_ttl = 3600 }
  local host_b = { host = "http://127.0.3.5:11434", update_interval = 60000, cache_ttl = 3600 }
  enqueue(true, "running", "")
  enqueue(true, "idle", "")
  local before = #calls
  for _ = 1, 3 do
    assert_equal(select(2, plugin.check_status(host_a)), "llama3.2:latest", "host A status")
    assert_equal(select(2, plugin.check_status(host_b)), nil, "host B status")
  end
  assert_equal(#calls, before + 2, "alternating hosts: one status request each")
  enqueue(true, "tags", "")
  enqueue(true, "tags", "")
  before = #calls
  for _ = 1, 3 do
    plugin.fetch_models(host_a)
    plugin.fetch_models(host_b)
  end
  assert_equal(#calls, before + 2, "alternating hosts: one model request each")
end

-- A wall clock that steps back (NTP, a restored VM) must not keep a cached
-- status or model list until it catches up.
do
  local real_time = os.time
  local fake_now = real_time()
  os.time = function(t) if t then return real_time(t) end return fake_now end -- luacheck: ignore
  local opts = { host = "http://127.0.3.6:11434", update_interval = 60000, cache_ttl = 60 }
  enqueue(true, "running", "")
  plugin.check_status(opts)
  enqueue(true, "tags", "")
  plugin.fetch_models(opts)
  fake_now = fake_now - 3600
  enqueue(true, "idle", "")
  local _, after_step = plugin.check_status(opts)
  assert_equal(after_step, nil, "status is checked again after the clock steps back")
  enqueue(true, "dash-names", "")
  assert_equal(#plugin.fetch_models(opts), 1, "models are fetched again after the clock steps back")
  os.time = real_time -- luacheck: ignore
end

-- Empty or non-string model.name falls back to model.model, matching the CLI
-- parsers; unsafe non-empty strings are still dropped without falling back.
do
  enqueue(true, "name-fallback", "")
  local fallback_models = plugin.fetch_models({ host = "http://127.0.5.1:11434", cache_ttl = 0 })
  assert_equal(#fallback_models, 3, "fallback model count")
  assert_equal(fallback_models[1].name, "empty-name:1b", "empty string name falls back to model")
  assert_equal(fallback_models[2].name, "num-name:2b", "numeric name falls back to model")
  assert_equal(fallback_models[3].name, "bool-name:3b", "boolean name falls back to model")

  enqueue(true, "name-fallback", "")
  local st, first, others = plugin.check_status({ host = "http://127.0.5.1:11434", update_interval = 0 })
  assert_equal(st, "running", "fallback running status")
  assert_equal(first, "empty-name:1b", "empty string running name falls back to model")
  assert_equal(others, 2, "remaining fallback running models counted, unsafe name skipped")
end

-- OLLAMA_HOST with stray brackets, as the CLI reads it.
do
  for _, case in ipairs({
    { "[::1", "http://[::1]:11434" },
    { "::1]", "http://[::1]:11434" },
    { "[::1]", "http://[::1]:11434" },
    { "[gpu-box]:1", "http://gpu-box:1" },
    { "fe80::1%eth0", "http://[fe80::1%eth0]:11434" },
    { "gpu-box:", "http://gpu-box:11434" },
    { "gpu-box/", "http://gpu-box:11434" },
    { "gpu-box:0", "http://gpu-box:11434" },
    { ":0", "http://127.0.0.1:11434" },
    { "http://gpu-box:0", "http://gpu-box:80" },
    { "https://gpu-box:00000", "https://gpu-box:443" },
    { "http://localhost:00080", "http://localhost:80" },
    { "http://[::1]:8080/", "http://[::1]:8080" },
    { "HTTP://gpu-box:11434", "http://gpu-box:11434" },
    { "HTTPS://ollama.example.com", "https://ollama.example.com:443" },
    { "HTTP://gpu-box", "http://gpu-box:80" },
    { "127.0.0.1:11434?v=1", "http://127.0.0.1:11434?v=1" },
    { "127.0.0.1:11434#frag", "http://127.0.0.1:11434#frag" },
    { "gpu-box?v=1", "http://gpu-box:11434?v=1" },
    { "https://ollama.example.com?v=1", "https://ollama.example.com:443?v=1" },
    { "http://user:pass@gpu-box", "http://user:pass@gpu-box:80" },
    { "user:pass@gpu-box:11434", "http://user:pass@gpu-box:11434" },
    { "user:pass@gpu-box", "http://user:pass@gpu-box:11434" },
    { "user@[::1]", "http://user@[::1]:11434" },
    { "user:pass@[::1]:8080", "http://user:pass@[::1]:8080" },
    { "user@:8080", "http://user@127.0.0.1:8080" },
    { "user:pass@2001:db8::1", "http://user:pass@[2001:db8::1]:11434" },
    { "[fe80::1%eth0]", "http://[fe80::1%eth0]:11434" },
    { "http://[fe80::1%25eth0]", "http://[fe80::1%25eth0]:80" },
  }) do
    fake_env.OLLAMA_HOST = case[1]
    local chat = dofile("plugin/init.lua").create_quick_chat_action({ default_model = "gemma:2b" })
    assert_equal(chat.options.set_environment_variables.OLLAMA_HOST, case[2], "OLLAMA_HOST=" .. case[1])
  end

  -- Without apply_to_config every status tick resolves options again: an
  -- unusable OLLAMA_HOST is logged once, not on every tick.
  fake_env.OLLAMA_HOST = "unix:///run/ollama.sock"
  local fresh = dofile("plugin/init.lua")
  local errors_before = #errors
  for _ = 1, 3 do
    enqueue(true, "idle", "")
    fresh.get_status_elements({ update_interval = 0 })
  end
  assert_equal(#errors, errors_before + 1, "an unusable OLLAMA_HOST is logged once")
  fake_env.OLLAMA_HOST = nil
end

-- Seeded property tests. TEST_SEED reproduces a failure.
do
  local seed = tonumber(os.getenv("TEST_SEED")) or 20261216
  math.randomseed(seed)
  local pieces = {
    "a", "llama3.2", ":", ":latest", "/", "-", "_", " ", "\27", "\27]52;c;", "\7", "\27[", "\0", "\n",
    "\127", "\194\155", "\194", "\255", "\192\155", "\237\160\128", "\226\128\174", "\226\129\166", "é",
    "東京", "🦙", "[", "]", "%", "http://", "https://", "'", "\"", "::1", "0.0.0.0", "?", "@",
  }
  local function random_string(count)
    local parts = {}
    for _ = 1, math.random(0, count) do parts[#parts + 1] = pieces[math.random(#pieces)] end
    return table.concat(parts)
  end
  local function random_value(depth)
    local kind = math.random(depth > 2 and 4 or 6)
    if kind == 1 then return random_string(8)
    elseif kind == 2 then return math.random(-5, 5) * 10 ^ math.random(0, 12)
    elseif kind == 3 then return math.random() < 0.5
    elseif kind == 4 then return nil
    end
    local value = {}
    for _ = 1, math.random(0, 4) do value[#value + 1] = random_value(depth + 1) end
    for _, key in ipairs({ "name", "model", "size", "details", "parameter_size", "models" }) do
      if math.random() < 0.4 then value[key] = random_value(depth + 1) end
    end
    return value
  end
  local function random_response_table()
    local models = {}
    for _ = 1, math.random(0, 5) do
      local model = random_value(1)
      if type(model) == "table" and math.random() < 0.7 then model.name = random_string(6) end
      models[#models + 1] = model
    end
    return math.random() < 0.9 and { models = models } or random_value(0)
  end

  -- Whatever the server sends, nothing raises and everything shown is safe.
  for iteration = 1, 300 do
    local where = string.format("seed %d, iteration %d", seed, iteration)
    random_response = random_response_table()
    local host = "http://127.0.4." .. iteration % 250 .. ":11434"
    enqueue(true, "random", "")
    local ok_status, shown = pcall(plugin.get_status_elements, { host = host, update_interval = 0 })
    assert(ok_status, where .. ": status raised " .. tostring(shown))
    for _, element in ipairs(shown) do
      if element.Text then assert(is_safe(element.Text), where .. string.format(": unsafe status %q", element.Text)) end
    end
    enqueue(true, "random", "")
    local picker_window = fake_window()
    local ok_picker, picker_err = pcall(plugin.create_model_selector_action({ host = host, cache_ttl = 0 }),
      picker_window, "pane")
    assert(ok_picker, where .. ": selector raised " .. tostring(picker_err))
    if picker_window.performed[1] then
      for _, choice in ipairs(picker_window.performed[1].action.options.choices) do
        assert(is_safe(choice.label), where .. string.format(": unsafe label %q", choice.label))
        assert(choice.id:sub(1, 1) ~= "-", where .. ": flag-like model id")
      end
    end
  end

  -- Whatever the session helper prints, the picker does not raise, shows
  -- only safe labels, and resumes only by a well-formed id.
  local id_pattern = "^%d%d%d%d%d%d%d%dT%d%d%d%d%d%dZ%-[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]$"
  local function random_session()
    local session = random_value(1)
    if type(session) ~= "table" then return session end
    if math.random() < 0.8 then
      session.id = math.random() < 0.8 and session_id(math.random(1, 28), string.format("%08x", math.random(0, 0xfffffff)))
        or random_string(6)
    end
    if math.random() < 0.8 then session.model = math.random() < 0.6 and "llama3.2" or random_string(4) end
    if math.random() < 0.8 then session.title = math.random() < 0.5 and "a question" or random_string(8) end
    if math.random() < 0.5 then session.updated = random_string(4) end
    if math.random() < 0.5 then session.messages = random_value(2) end
    return session
  end
  local offered = 0
  for iteration = 1, 500 do
    local where = string.format("seed %d, session iteration %d", seed, iteration)
    local sessions = {}
    for _ = 1, math.random(0, 6) do sessions[#sessions + 1] = random_session() end
    session_response = math.random() < 0.9 and { sessions = sessions } or random_value(0)
    enqueue(true, "sessions", "")
    local picker_window = fake_window()
    local ok_picker, picker_err = pcall(plugin.create_session_picker_action(session_opts), picker_window, "pane")
    assert(ok_picker, where .. ": picker raised " .. tostring(picker_err))
    if picker_window.performed[1] then
      local picker = picker_window.performed[1].action.options
      for index, choice in ipairs(picker.choices) do
        assert(is_safe(choice.label), where .. string.format(": unsafe label %q", choice.label))
        if index < #picker.choices then
          offered = offered + 1
          assert(choice.id:match(id_pattern), where .. string.format(": bad id %q", choice.id))
          local resumed = fake_window()
          picker.action(resumed, "pane", choice.id, choice.label)
          local args = resumed.performed[1].action.options.args
          assert_equal(args[#args - 1] .. " " .. args[#args], "--resume " .. choice.id, where .. ": resume args")
          assert(is_safe(resumed.performed[1].action.options.set_environment_variables.OLLAMA_MODEL),
            where .. ": unsafe OLLAMA_MODEL")
        end
      end
    end
  end
  assert(offered > 20, "the session property test offered sessions: " .. offered)

  -- Whatever OLLAMA_HOST holds, apply_to_config does not raise and the host
  -- is an http(s) URL with a hostname.
  for iteration = 1, 500 do
    fake_env.OLLAMA_HOST = random_string(10)
    local ok_apply, applied_opts = pcall(dofile("plugin/init.lua").apply_to_config, {},
      { keys = { select_model = false, quick_chat = false } })
    local where = string.format("seed %d, iteration %d, OLLAMA_HOST %q", seed, iteration, fake_env.OLLAMA_HOST)
    assert(ok_apply, where .. ": raised " .. tostring(applied_opts))
    assert(applied_opts.host:match("^https?://[^/]"), where .. ": host " .. applied_opts.host)
  end
  fake_env.OLLAMA_HOST = nil
end

assert_equal(#unexpected, 0, "unexpected process calls: " .. table.concat(unexpected, "; "))

print("all tests passed")
