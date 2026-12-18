-- The session picker end to end, without WezTerm's UI: the command lines the
-- plugin builds are run for real (the real helpers/chat.py, a scratch
-- sessions directory) against tests/fake_ollama.py, started by tests/http.sh.
-- A chat is saved, listed by the picker, resumed with its history, and
-- deleted; hostile files dropped into the directory are listed safely or not
-- at all. Never a real Ollama.

local base = assert(os.getenv("FAKE_OLLAMA"), "run through tests/http.sh")
local tmpdir = assert(os.getenv("TEST_TMPDIR"), "run through tests/http.sh")
local python = os.getenv("PYTHON") or "python3"
local sessions_dir = tmpdir .. "/home dir/sessions" -- a space, and a parent that does not exist yet
local errors = {}

local function shell_quote(value)
  return "'" .. tostring(value):gsub("'", "'\\''") .. "'"
end

local function assert_equal(actual, expected, message)
  if actual ~= expected then
    error(string.format("%s: expected %s, got %s", message, tostring(expected), tostring(actual)))
  end
end

-- argv in, (success, stdout, stderr) out, like WezTerm's run_child_process.
-- `input` is typed into the program, as a user would in the chat tab.
local function run(argv, input, env)
  local quoted = {}
  for index, arg in ipairs(argv) do
    quoted[index] = shell_quote(arg)
  end
  local prefix = ""
  for name, value in pairs(env or {}) do
    prefix = prefix .. name .. "=" .. shell_quote(value) .. " "
  end
  local in_path, err_path = tmpdir .. "/stdin", tmpdir .. "/stderr"
  local in_file = assert(io.open(in_path, "w"))
  in_file:write(input or "")
  in_file:close()
  local pipe = assert(io.popen(prefix .. table.concat(quoted, " ") .. " <" .. shell_quote(in_path)
    .. " 2>" .. shell_quote(err_path)))
  local stdout = pipe:read("a")
  local success = pipe:close()
  local err_file = assert(io.open(err_path))
  local stderr = err_file:read("a")
  err_file:close()
  return success == true, stdout, stderr
end

-- A small JSON reader for the helper's --list-sessions output. WezTerm's own
-- parser is stricter; `make integration` runs the same listing through it.
local function json_decode(text)
  local position = 1
  local value
  local function skip()
    position = text:find("[^ \t\r\n]", position) or #text + 1
  end
  local function fail(what)
    error("invalid JSON (" .. what .. ") at " .. position, 0)
  end
  local function string_value()
    local parts = {}
    position = position + 1
    while true do
      local ch = text:sub(position, position)
      if ch == "" then
        fail("unterminated string")
      elseif ch == '"' then
        position = position + 1
        return table.concat(parts)
      elseif ch == "\\" then
        local escape = text:sub(position + 1, position + 1)
        if escape == "u" then
          local code = tonumber(text:sub(position + 2, position + 5), 16) or fail("bad escape")
          position = position + 6
          if code >= 0xD800 and code <= 0xDBFF and text:sub(position, position + 1) == "\\u" then
            local low = tonumber(text:sub(position + 2, position + 5), 16) or fail("bad escape")
            code = 0x10000 + (code - 0xD800) * 0x400 + (low - 0xDC00)
            position = position + 6
          end
          parts[#parts + 1] = utf8.char(code)
        else
          local plain = ({ b = "\b", f = "\f", n = "\n", r = "\r", t = "\t", ['"'] = '"', ["\\"] = "\\", ["/"] = "/" })[escape]
          parts[#parts + 1] = plain or fail("bad escape")
          position = position + 2
        end
      else
        parts[#parts + 1] = ch
        position = position + 1
      end
    end
  end
  function value()
    skip()
    local ch = text:sub(position, position)
    if ch == "{" or ch == "[" then
      local result, close = {}, ch == "{" and "}" or "]"
      position = position + 1
      skip()
      if text:sub(position, position) == close then
        position = position + 1
        return result
      end
      while true do
        if ch == "{" then
          skip()
          local key = text:sub(position, position) == '"' and string_value() or fail("key")
          skip()
          if text:sub(position, position) ~= ":" then fail("colon") end
          position = position + 1
          result[key] = value()
        else
          result[#result + 1] = value()
        end
        skip()
        local separator = text:sub(position, position)
        position = position + 1
        if separator == close then
          return result
        elseif separator ~= "," then
          fail("separator")
        end
      end
    elseif ch == '"' then
      return string_value()
    end
    local literal = text:match("^-?%d+%.?%d*[eE]?[+-]?%d*", position)
    if literal and literal ~= "" then
      position = position + #literal
      return tonumber(literal)
    end
    for name, constant in pairs({ ["true"] = true, ["false"] = false }) do
      if text:sub(position, position + #name - 1) == name then
        position = position + #name
        return constant
      end
    end
    if text:sub(position, position + 3) == "null" then
      position = position + 4
      return nil
    end
    fail("value")
  end
  local result = value()
  skip()
  if position <= #text then fail("trailing data") end
  return result
end

local wezterm = { action = {} }
function wezterm.run_child_process(argv)
  return run(argv)
end
function wezterm.json_parse(text)
  return json_decode(text)
end
function wezterm.log_error(message)
  table.insert(errors, message)
end
function wezterm.action_callback(callback)
  return callback
end
function wezterm.action.InputSelector(options)
  return { kind = "InputSelector", options = options }
end
function wezterm.action.SpawnCommandInNewTab(options)
  return { kind = "SpawnCommandInNewTab", options = options }
end
package.preload.wezterm = function()
  return wezterm
end

local function fake_window()
  local window = { toasts = {}, performed = {} }
  function window:toast_notification(title, message)
    table.insert(self.toasts, title .. ": " .. message)
  end
  function window:perform_action(action, pane)
    table.insert(self.performed, { action = action, pane = pane })
  end
  return window
end

local function is_safe(text)
  return utf8.len(text) ~= nil and not text:find("[\0-\31\127]") and not text:find("\194[\128-\159]")
    and not text:find("\226\128[\170-\174]") and not text:find("\226\129[\166-\169]")
end

-- What WezTerm does with SpawnCommandInNewTab, with the typing scripted.
local function run_tab(action, typed)
  assert_equal(action.kind, "SpawnCommandInNewTab", "a chat tab is spawned")
  return run(action.options.args, typed, action.options.set_environment_variables)
end

local function open_picker(plugin, opts)
  local window = fake_window()
  plugin.create_session_picker_action(opts)(window, "pane")
  return window.performed[1] and window.performed[1].action.options, window
end

local function write_file(name, content)
  local file = assert(io.open(sessions_dir .. "/" .. name, "w"))
  file:write(content)
  file:close()
end

local function file_exists(name)
  local file = io.open(sessions_dir .. "/" .. name)
  if file then
    file:close()
  end
  return file ~= nil
end

local plugin = dofile("plugin/init.lua")
local opts = {
  host = base .. "/recall", python_path = python, save_sessions = true, sessions_dir = sessions_dir,
  default_model = "llama3.2:latest", max_sessions = 4,
}

-- Nothing saved yet, and no directory: an empty picker, not an error.
local picker, window = open_picker(plugin, opts)
assert_equal(picker, nil, "no picker without sessions")
assert_equal(window.toasts[1], "Ollama: No saved sessions found", "empty picker toast")
assert_equal(#errors, 0, "an absent sessions directory is not an error: " .. tostring(errors[1]))

-- A chat started through the plugin is saved as it goes.
local ok, output, stderr = run_tab(plugin.create_quick_chat_action(opts),
  "what is a llama?\nand an alpaca? \27]52;c;cHduZWQ=\7\n/bye\n")
assert(ok, "the chat ran: " .. stderr)
assert(output:find("[1] user: what is a llama?", 1, true), "first reply: " .. output)
assert(output:find("[3] user: what is a llama? | assistant: [1] user: what is a llama? | user: and an alpaca?", 1, true),
  "second reply has the context: " .. output)

picker = open_picker(plugin, opts)
assert_equal(#picker.choices, 2, "one session and the delete entry")
assert(picker.choices[1].label:match("^what is a llama%?  %(llama3%.2:latest, %d%d%d%d%-%d%d%-%d%d %d%d:%d%d%)$"),
  "label is the first user line, the model and the time: " .. picker.choices[1].label)
local first_id = picker.choices[1].id
assert(file_exists(first_id .. ".json"), "the session file is named by its id")

-- Resuming shows the earlier turns and sends them to the model.
local tab = fake_window()
picker.action(tab, "pane", first_id, picker.choices[1].label)
ok, output, stderr = run_tab(tab.performed[1].action, "which is bigger?\n")
assert(ok, "the resumed chat ran: " .. stderr)
assert(output:find("llama3.2:latest on " .. base, 1, true), "the model comes from the session: " .. output)
assert(output:find(">>> what is a llama?\n[1] user: what is a llama?\n\n>>> and an alpaca? \n", 1, true),
  "history is shown: " .. output)
assert(output:find("[5] user: what is a llama? | ", 1, true), "history is sent: " .. output)
assert(output:find("| user: which is bigger?", 1, true), "the new message follows the history: " .. output)
assert(not output:find("\27", 1, true) and not output:find("cHduZWQ", 1, true), "nothing unsafe is replayed")

-- A hostile reply is saved and listed as text.
ok, output, stderr = run_tab(plugin.create_quick_chat_action({
  host = base .. "/hostile", python_path = python, save_sessions = true, sessions_dir = sessions_dir,
  default_model = "m", max_sessions = 4,
}), "\27]0;pwned\7hostile \27[31mtitle\n")
assert(ok, "the hostile chat ran: " .. stderr)

-- Files someone else put there: only well-formed sessions are offered, and
-- every label is safe to show.
local head = '{"format":"wezterm-ollama-session","version":1,'
write_file("20261201T000000Z-00000001.json", head .. '"model":"m","messages":[{"role":"user","content":'
  .. '"\\u001b]52;c;cHduZWQ=\\u0007\\u202edropped\\u001b[2J in\\nsecond line"},{"role":"assistant","content":"x"}]}')
write_file("20261201T000000Z-00000002.json", head .. '"model":"\\u001b]52;c;eA==\\u0007m","messages":[]}')
write_file("20261201T000000Z-00000003.json", "not json")
write_file("20261201T000000Z-00000004.json", ("["):rep(100000))
write_file("20261201T000000Z-00000005.json", head .. '"model":"--help","messages":[{"role":"user","content":"x"}]}')
write_file("notes.json", head .. '"model":"m","messages":[{"role":"user","content":"wrong name"}]}')
write_file("llama3.2_2026-12-01.json", "{}")
os.execute("ln -s /etc/passwd " .. shell_quote(sessions_dir .. "/20261201T000000Z-00000006.json"))
os.execute("mkfifo " .. shell_quote(sessions_dir .. "/20261201T000000Z-00000007.json"))

picker = open_picker(plugin, opts)
local labels = {}
for index, choice in ipairs(picker.choices) do
  assert(is_safe(choice.label), string.format("unsafe label %q", choice.label))
  labels[index] = choice.label:gsub("  %(.*$", "")
end
-- Newest first by when the file was last written, whatever its name says.
assert_equal(table.concat(labels, "|"), "dropped in|hostile title|what is a llama?|Delete a saved session...",
  "the picker lists the usable sessions, newest first")
assert(picker.choices[2].label:find("(m, ", 1, true), "the hostile chat's model: " .. picker.choices[2].label)

-- The dropped-in file can be resumed; what it holds is shown as text.
tab = fake_window()
assert_equal(picker.choices[1].id, "20261201T000000Z-00000001", "the dropped-in session's id")
picker.action(tab, "pane", picker.choices[1].id, picker.choices[1].label)
ok, output, stderr = run_tab(tab.performed[1].action, "hello\n")
assert(ok, "the dropped-in session resumed: " .. stderr)
assert(output:find(">>> dropped in\nsecond line\nx\n", 1, true), "its history is shown as text: " .. output)
assert(not output:find("\27", 1, true) and not output:find("cHduZWQ", 1, true), "nothing unsafe is replayed")

-- Deleting from the picker removes that file and nothing else.
picker = open_picker(plugin, opts)
tab = fake_window()
picker.action(tab, "pane", "delete", "Delete a saved session...")
local delete_picker = tab.performed[1].action.options
local doomed
for _, choice in ipairs(delete_picker.choices) do
  if choice.label:find("^what is a llama") then
    doomed = choice
  end
end
assert_equal(doomed and doomed.id, first_id, "the delete selector offers the session")
local toasted = fake_window()
delete_picker.action(toasted, "pane", doomed.id, doomed.label)
assert_equal(toasted.toasts[1], "Ollama: Deleted: what is a llama?", "deletion toast")
assert(not file_exists(first_id .. ".json"), "the session file is gone")
assert(file_exists("notes.json") and file_exists("20261201T000000Z-00000003.json"), "other files are untouched")
delete_picker.action(toasted, "pane", doomed.id, doomed.label)
assert(toasted.toasts[2]:find("Could not delete", 1, true), "deleting it twice is reported")
assert(errors[#errors]:find("there is no such session", 1, true), "and logged: " .. errors[#errors])

-- max_sessions bounds the directory: each new chat removes the oldest.
for index = 1, 5 do
  ok, output, stderr = run_tab(plugin.create_quick_chat_action(opts), "chat number " .. index .. "\n")
  assert(ok, "chat " .. index .. " ran: " .. stderr)
end
local listed = plugin.list_sessions(opts)
assert_equal(#listed, 4, "at most max_sessions sessions are kept and listed")
for index, session in ipairs(listed) do
  assert(session.title:match("^chat number %d$"), "the newest chats are the ones kept: " .. session.title)
  assert_equal(session.messages, 2, "message count " .. index)
end
assert(not file_exists("20261201T000000Z-00000001.json"), "the oldest session was pruned")
assert(file_exists("notes.json") and file_exists("llama3.2_2026-12-01.json"), "files that are not sessions are kept")

-- With safe_chat = false, `ollama run` is started with no session options.
local unsafe = plugin.create_quick_chat_action({
  host = base .. "/recall", safe_chat = false, save_sessions = true, sessions_dir = sessions_dir,
  default_model = "m", ollama_path = "/nonexistent/ollama",
})
assert_equal(table.concat(unsafe.options.args, " "), "/nonexistent/ollama run m", "ollama run takes no session")

print("all session tests passed")
