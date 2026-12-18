-- Loaded by the real WezTerm in tests/integration.sh (`make integration`).
local wezterm = require("wezterm")
-- require() passes the file's path to the chunk, which is how the plugin
-- finds helpers/chat.py (wezterm.plugin.require does the same).
package.path = (os.getenv("TEST_REPO_DIR") or ".") .. "/?.lua;" .. package.path
local plugin = require("plugin.init")
local config = wezterm.config_builder()

local sessions_dir = os.getenv("TEST_SESSIONS_DIR")
if not sessions_dir then
  plugin.apply_to_config(config)
  return config
end

-- With a scratch sessions directory: bind the picker, and write down what it
-- would list, read through WezTerm's own run_child_process and json_parse.
plugin.apply_to_config(config, {
  save_sessions = true,
  sessions_dir = sessions_dir,
  python_path = os.getenv("TEST_PYTHON"),
})
local out = assert(io.open(assert(os.getenv("TEST_SESSIONS_OUT")), "w"))
for _, session in ipairs(plugin.list_sessions()) do
  out:write(table.concat({ session.id, session.model, session.title, tostring(session.messages) }, "\t"), "\n")
end
out:close()

return config
