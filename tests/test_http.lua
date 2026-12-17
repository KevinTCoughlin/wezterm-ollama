-- Runs the plugin's requests through the real curl against tests/fake_ollama.py
-- (started by tests/http.sh), so the curl flags themselves are under test:
-- --fail, the timeouts and the response size bound. Never a real Ollama.

local base = assert(os.getenv("FAKE_OLLAMA"), "run through tests/http.sh")
local tmpdir = assert(os.getenv("TEST_TMPDIR"), "run through tests/http.sh")
local errors = {}

local function shell_quote(value)
  return "'" .. tostring(value):gsub("'", "'\\''") .. "'"
end

-- Like WezTerm's run_child_process: argv in, (success, stdout, stderr) out.
local wezterm = { action = {} }
function wezterm.run_child_process(argv)
  local quoted = {}
  for index, arg in ipairs(argv) do
    quoted[index] = shell_quote(arg)
  end
  local err_path = tmpdir .. "/stderr"
  local pipe = assert(io.popen(table.concat(quoted, " ") .. " 2>" .. shell_quote(err_path)))
  local stdout = pipe:read("a")
  local success = pipe:close()
  local err_file = io.open(err_path)
  local stderr = err_file and err_file:read("a") or ""
  if err_file then
    err_file:close()
  end
  return success == true, stdout, stderr
end

-- Stricter than needed in one way only: WezTerm's parser also rejects
-- trailing data and invalid UTF-8, which is what these cases check.
function wezterm.json_parse(text)
  if not utf8.len(text) then
    error("invalid utf-8")
  end
  if text:match("^%s*$") or text:find("}%s*\n%s*{") then
    error("invalid JSON")
  end
  if text == '{"models":[{"name":"llama3.2:latest","model":"llama3.2:latest","size":2147483648,'
      .. '"details":{"parameter_size":"3B"}}]}' then
    return { models = { { name = "llama3.2:latest", size = 2147483648, details = { parameter_size = "3B" } } } }
  elseif text == '{"models":[{"name":"llama3.2:latest","model":"llama3.2:latest"}]}' then
    return { models = { { name = "llama3.2:latest" } } }
  elseif text == '{"error":"unexpected server status"}' then
    return { error = "unexpected server status" }
  end
  error("invalid JSON: " .. text:sub(1, 40))
end

function wezterm.log_error(message)
  table.insert(errors, message)
end

package.preload.wezterm = function()
  return wezterm
end

local function assert_equal(actual, expected, message)
  if actual ~= expected then
    error(string.format("%s: expected %s, got %s", message, tostring(expected), tostring(actual)))
  end
end

local plugin = dofile("plugin/init.lua")

local function status(case)
  return plugin.check_status({ host = base .. "/" .. case, update_interval = 0 })
end

local function models(case)
  return plugin.fetch_models({ host = base .. "/" .. case, cache_ttl = 0 })
end

local s, m = status("ok")
assert_equal(s, "running", "running server")
assert_equal(m, "llama3.2:latest", "loaded model")
assert_equal(#models("ok"), 1, "model list")

-- An HTTP error status, even with a JSON body, is an unavailable server.
assert_equal(status("error"), "stopped", "HTTP 500")
assert(errors[#errors]:match("returned error: 500"), "HTTP error logged: " .. errors[#errors])
assert_equal(#models("missing"), 0, "HTTP 404 model list")

-- An error object with a 200, streamed NDJSON, a cut-off body and invalid
-- UTF-8 are all read as unavailable without raising.
for _, case in ipairs({ "error200", "ndjson", "truncated", "notutf8" }) do
  assert_equal(status(case), "stopped", case .. " status")
  assert_equal(#models(case), 0, case .. " model list")
end

-- A server that accepts but never answers is cut off by --max-time.
local started = os.time()
assert_equal(status("hang"), "stopped", "hung server")
assert(os.time() - started <= 3, "status request bounded to about a second")
assert(errors[#errors]:match("%(28%)"), "timeout logged: " .. errors[#errors])

-- A body far larger than any Ollama answer is cut off, not read into memory.
assert_equal(#models("huge"), 0, "oversized response")
assert(errors[#errors]:match("%(63%)"), "size limit logged: " .. errors[#errors])

-- The host is a literal URL: curl must not expand {x} as a glob.
assert_equal(status("brace{x}"), "running", "braces in the host path reach the server literally")

-- Nothing listening.
local closed = base:gsub(":%d+$", ":1")
assert_equal(plugin.check_status({ host = closed, update_interval = 0 }), "stopped", "connection refused")
assert(errors[#errors]:match("%(7%)"), "connection failure logged: " .. errors[#errors])

-- With no host configured, OLLAMA_HOST (tests/http.sh sets it to the fake
-- server's /ok case) replaces the default host; a host given to
-- apply_to_config wins over it, and helpers called with partial options keep it.
assert_equal(os.getenv("OLLAMA_HOST"), base:gsub("^http://", "") .. "/ok", "http.sh sets OLLAMA_HOST")
s, m = plugin.check_status({ update_interval = 0 })
assert_equal(s, "running", "OLLAMA_HOST server status")
assert_equal(m, "llama3.2:latest", "OLLAMA_HOST loaded model")

local no_keys = { select_model = false, quick_chat = false }
plugin.apply_to_config({}, { host = base .. "/error", keys = no_keys })
assert_equal(plugin.check_status({ update_interval = 0 }), "stopped", "configured host wins over OLLAMA_HOST")
assert(errors[#errors]:match("returned error: 500"), "configured host was queried: " .. errors[#errors])

plugin.apply_to_config({}, { host = base .. "/ok", keys = no_keys })
assert_equal(#plugin.fetch_models({ cache_ttl = 0 }), 1, "partial options keep the configured host")
assert_equal(#plugin.fetch_models({ host = base .. "/missing", cache_ttl = 0 }), 0, "a per-call host wins")

print("all http tests passed")
