local responses = {}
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
  return table.unpack(response)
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
  elseif value == "wrong-shape" then
    return { message = "not an Ollama model response" }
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

local plugin = dofile("plugin/init.lua")

assert_equal(plugin._VERSION, "1.0.0", "version")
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
})
assert_equal(action.kind, "SpawnCommandInNewTab", "quick chat action")
assert_equal(action.options.args[1], "/custom/ollama", "custom executable")
assert_equal(action.options.args[3], "gemma:2b", "custom default model")

local config = {}
local options = plugin.apply_to_config(config, {
  keys = { select_model = false, quick_chat = false },
  sessions_dir = "~/.ollama/test-sessions",
})
assert_equal(#config.keys, 0, "disabled default keys")
assert_equal(options.host, "http://127.0.0.1:11434", "default host")
assert_equal(options.sessions_dir, os.getenv("HOME") .. "/.ollama/test-sessions", "home expansion")

assert_equal(#unexpected, 0, "unexpected process calls: " .. table.concat(unexpected, "; "))

print("all tests passed")
