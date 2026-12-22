-- Prefix completion for commands typed in this session. The profile owns the key.
local M = { name = "autocomplete", version = "1.1" }
local menu = require("menu")
local limit = 500
local commands, recent = {}, {}
local cycle, previous
local serial = 0
local sensitive = {
  password = true, passwd = true, pass = true, login = true,
  connect = true, autologin = true, token = true, auth = true,
}

local function reset()
  commands, recent = {}, {}
  cycle, previous, serial = nil, nil, 0
end

M.on_disconnect = reset
M.on_connect = reset
M.on_unload = reset

-- Learn before aliases, never from a plugin's mud.send or mud.execute.
-- Store only numeric IDs in the rolling frequency and transition window.
function M.on_user_input(line)
  cycle = nil
  local verb = line:match("^/?([^%s]+)")
  if not mud.connected() or mud.server_echo() or not verb or sensitive[verb:lower()]
      or line:find("^%s") or line:find("%c") or #line >= 4096 then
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
    if #text > #prefix and text:sub(1, #prefix) == prefix
        and (prefix ~= "" or hits >= 2) then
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
  if not mud.connected() or mud.server_echo() or menu.is_open()
      or input.selection() or input.line_count() ~= 1 then
    cycle = nil
    return false
  end
  local text = input.text()
  -- input.cursor() is one-based and counts UTF-8 characters, not bytes.
  local _, chars = text:gsub("[^\128-\191]", "")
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
