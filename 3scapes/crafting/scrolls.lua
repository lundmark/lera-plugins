-- Local scroll preference and drop notice handling shared by Automation and /craft.
--
-- Recipe scroll drops are announced in plain output, not over GMCP, so they are
-- read from the text. The server sends the notice from one place, _deliver_scroll
-- in crafting_daemon.c, as one message:
--
--   Something glints among the remains -- a <Recipe Name> recipe scroll! You
--   tuck it away; it is bound to you.
--
-- The line itself is always passed on unchanged.
local M = {}
local auto_read = false
local scroll_notice

function M.load()
  store.load()
  local saved = store.get()
  auto_read = type(saved) == "table" and saved.auto_read == true
end

function M.auto_read() return auto_read end

function M.reset()
  scroll_notice = nil
end

function M.set_auto_read(enabled)
  auto_read = enabled
  M.reset()
  local saved = store.get()
  if type(saved) ~= "table" then saved = {} end
  saved.auto_read = enabled
  if not (store.set(saved) and store.save()) then
    buffer.color_print(nil, nil, "[Crafting] Could not save the auto-read setting for next time.")
  end
end

local DROP_START = "Something glints among the remains --"
local DROP_LEAD = "Something glints"
local DROP_NAMED = " recipe scroll!"
local DROP_TAIL = " You tuck it away; it is bound to you."
local DROP_LIMIT = 200

local function starts_with(text, start) return text:sub(1, #start) == start end

-- Splits a notice into the recipe's name and the text after "recipe scroll!".
-- Nil while the notice has not come that far.
local function parse(notice)
  if not starts_with(notice, DROP_START) then return nil end
  local first, last = notice:find(DROP_NAMED, #DROP_START + 1, true)
  if not first then return nil end
  local name = notice:sub(#DROP_START + 1, first - 1):match("^ an? (.+)$")
  return name, notice:sub(last + 1)
end

-- Whether the text so far can still grow into a whole notice.
local function possible(notice)
  if #notice > DROP_LIMIT then return false end
  if not starts_with(notice, DROP_START) then return starts_with(DROP_START, notice) end
  local name, tail = parse(notice)
  return not name or starts_with(DROP_TAIL, tail)
end

-- Tell the player of the scroll, with the command that reads it if there is one.
local function announce(name, command)
  buffer.color_print(nil, "FFFFFF", "[Crafting] Recipe scroll dropped: " .. name
    .. (command and (" (" .. command .. ")") or ""))
end

-- The whole notice came, so the scroll is in the player's pack: read it or say
-- how. A name that could not safely go into a command is only announced.
local function delivered(name)
  local command = name:match("^[%w][%w .'&(),%-]*$") and ("read " .. name .. " scroll")
  if command and auto_read and mud.send(command) then return end
  announce(name, command)
end

-- Give up on the notice so far. If it got as far as naming the scroll, the
-- player is told, but without the delivery it may not be in their pack.
local function abandon()
  local name = scroll_notice and parse(scroll_notice)
  scroll_notice = nil
  if name then announce(name) end
end

-- The server can wrap the notice through the recipe name or the delivery
-- confirmation. Wait for the complete notice before sending a targeted read.
-- The notice must start its line, so that nobody can set off a read by saying
-- the words in a tell or on a channel. A notice that lands behind a prompt on
-- the same line is missed for that reason.
function M.on_line(raw)
  if not scroll_notice and not raw:find(DROP_LEAD, 1, true) then return raw end

  local plain = raw:gsub("\27%[[0-9;?]*[ -/]*[@-~]", ""):match("^%s*(.-)%s*$")
  local notice
  if starts_with(plain, DROP_LEAD) then
    abandon()
    notice = plain
  elseif scroll_notice and plain ~= "" then
    notice = scroll_notice .. " " .. plain
  end
  if not notice then
    abandon()
    return raw
  end

  -- A line that does not continue the notice ends it. One that came whole but
  -- worded otherwise is kept just long enough to be announced.
  if not possible(notice) then
    if not scroll_notice then scroll_notice = notice end
    abandon()
    return raw
  end

  local name, tail = parse(notice)
  scroll_notice = notice
  if name and tail == DROP_TAIL then
    scroll_notice = nil
    delivered(name)
  end
  return raw
end

return M
