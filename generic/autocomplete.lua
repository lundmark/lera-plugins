-- Prefix completion for commands typed in this session. The profile owns the key.
local M = { name = "autocomplete", version = "1.0" }
local menu = require("menu")
local limit = 500
local commands = {}
local cycle
local sensitive = {
  password = true, passwd = true, pass = true, login = true,
  connect = true, autologin = true, token = true, auth = true,
}

local function reset()
  commands, cycle = {}, nil
end

M.on_disconnect = reset
M.on_connect = reset
M.on_unload = reset

-- Lera calls this before aliases, never for a plugin's mud.send or mud.execute.
-- Keep no disk copy and never import history that might contain hidden input.
function M.on_user_input(line)
  cycle = nil
  if not mud.connected() or mud.server_echo() or line == ""
      or line:find("^%s") or line:find("%c") or #line >= 4096 then return end
  local verb = line:match("^/?([^%s]+)")
  if not verb or sensitive[verb:lower()] then return end
  for i = #commands, 1, -1 do
    if commands[i] == line then
      table.remove(commands, i)
      break
    end
  end
  commands[#commands + 1] = line
  if #commands > limit then table.remove(commands, 1) end
end

function M.complete()
  if not mud.connected() or mud.server_echo() or menu.is_open()
      or input.selection() or input.line_count() ~= 1 then
    cycle = nil
    return false
  end
  local text = input.text()
  -- input.cursor() is one-based and counts UTF-8 characters, not bytes.
  local _, chars = text:gsub("[^\128-\191]", "")
  if text == "" or input.cursor() ~= chars + 1 then
    cycle = nil
    return false
  end
  if not cycle or cycle.last ~= text then
    cycle = { prefix = text, index = #commands }
  end
  local prefix = cycle.prefix
  for i = cycle.index, 1, -1 do
    local candidate = commands[i]
    if #candidate > #prefix and candidate:sub(1, #prefix) == prefix then
      cycle.index, cycle.last = i - 1, candidate
      input.set_text(candidate)
      return true
    end
  end
  cycle = nil
  if text == prefix then return false end
  input.set_text(prefix)
  return true
end

return M
