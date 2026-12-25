-- Prefix completion for commands typed in this session. The profile owns the key.
local M = { name = "autocomplete", version = "1.3" }
local menu = require("menu")
local command = require("command")
local command_id
local enabled = true
local limit = 500
local max_bytes = 256
local commands, recent = {}, {}
local cycle, previous
local serial = 0
local sensitive = {
  password = true, passwd = true, pass = true, login = true,
  connect = true, autologin = true, token = true, auth = true, pushn = true,
  changepassword = true, chpass = true, passphrase = true, autocomplete = true,
}

local function reset()
  commands, recent = {}, {}
  cycle, previous, serial = nil, nil, 0
end

M.on_disconnect = reset
M.on_connect = reset

local function configure(args)
  local action = (args or ""):match("^%s*(.-)%s*$"):lower()
  if action == "off" or action == "clear" then
    reset()
    if action == "off" then enabled = false end
  elseif action == "on" then
    enabled = true
  elseif action ~= "" and action ~= "status" then
    print("Usage: /autocomplete [status|clear|off|on]")
    return
  end
  print(string.format("[autocomplete] %s | %d/%d distinct commands | %d recent submissions",
    enabled and "on" or "off", #commands, limit, #recent))
end

function M.on_load()
  command_id = assert(command.register({
    name = "/autocomplete", usage = "/autocomplete [status|clear|off|on]", accepts_args = true,
    summary = "Check, clear or disable session command completion", handler = configure,
  }))
end

function M.on_unload()
  reset()
  if command_id then command.unregister(command_id); command_id = nil end
end

-- A stack is observed before splitting, and its separator is configurable.
-- Reject the whole line if a credential verb follows a potential separator.
-- The separator can be a letter, so unmistakable words count anywhere. An alias
-- or client command can hold a login further in, so there every word counts.
local function private_line(line)
  if line == "" or #line > max_bytes or line:find("^%s") or line:find("%c") then return true end
  local lower = ";" .. line:lower()
  if lower:find("password", 1, true) or lower:find("passwd", 1, true)
      or lower:find("passphrase", 1, true) then
    return true
  end
  local nested = lower:find("/%a") or lower:find("%p%s*alias%f[%A]")
  for word in lower:gmatch(nested and "%a+" or "%p%s*(%a+)") do
    if sensitive[word] then return true end
  end
  return false
end

-- Learn before aliases, never from a plugin's mud.send or mud.execute.
-- Store only numeric IDs in the rolling frequency and transition window.
function M.on_user_input(line)
  cycle = nil
  if not enabled or not mud.connected() or mud.server_echo() or private_line(line) then
    previous = nil
    return
  end
  serial = serial + 1
  local entry
  for i = #commands, 1, -1 do
    if commands[i].text == line then
      entry = table.remove(commands, i)
      break
    end
  end
  entry = entry or { text = line, id = serial }
  entry.last = serial
  commands[#commands + 1] = entry
  if #commands > limit then table.remove(commands, 1) end
  recent[(serial - 1) % limit + 1] = { id = entry.id, after = previous }
  previous = entry.id
end

-- Prefer repeated sequences, then frequency, breaking ties by recency.
-- An empty prompt needs at least two observations of that exact transition.
local function matches(prefix)
  local count, follows, result = {}, {}, {}
  local size, first = #prefix, prefix:byte()
  for _, event in ipairs(recent) do
    local id = event.id
    count[id] = (count[id] or 0) + 1
    if previous and event.after == previous then
      follows[id] = (follows[id] or 0) + 1
    end
  end
  for _, entry in ipairs(commands) do
    local text = entry.text
    local hits = follows[entry.id] or 0
    -- Compare the first byte before copying a prefix out of every command.
    if #text > size and (not first or text:byte() == first)
        and text:sub(1, size) == prefix and (first or hits >= 2) then
      result[#result + 1] = { text = text, last = entry.last,
        follows = hits >= 2 and hits or 0, count = count[entry.id] or 0 }
    end
  end
  table.sort(result, function(a, b)
    if a.follows ~= b.follows then return a.follows > b.follows end
    if a.count ~= b.count then return a.count > b.count end
    return a.last > b.last
  end)
  return result
end

function M.complete()
  if not enabled or not mud.connected() or mud.server_echo() or menu.is_open()
      or input.selection() or input.line_count() ~= 1 then
    cycle = nil
    return false
  end
  local text = input.text()
  -- input.cursor() is one-based and counts UTF-8 characters, not bytes.
  local chars = #text
  if text:find("[\128-\255]") then
    chars = select(2, text:gsub("[^\128-\191]", ""))
  end
  if input.cursor() ~= chars + 1 then
    cycle = nil
    return false
  end
  if not cycle or cycle.last ~= text then
    cycle = { prefix = text, items = matches(text), index = 1 }
  end
  local item = cycle.items[cycle.index]
  if item then
    cycle.index, cycle.last = cycle.index + 1, item.text
    input.set_text(item.text)
    return true
  end
  local prefix = cycle.prefix
  cycle = nil
  if text == prefix then return false end
  input.set_text(prefix)
  return true
end

return M
