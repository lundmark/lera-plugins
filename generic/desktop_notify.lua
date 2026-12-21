-- Optional desktop mirror for accepted push_notify messages. No raw text
-- triggers or credentials. Only the profile can register the helper.
local M = { name = "desktop_notify", version = "1.0", priority = 51 }
M.window_launcher = { label = "Desktop alerts", compact_label = "Alerts", order = 70 }

local command = require("command")
local prefs, queue, running, tick, command_id
local window, hits, opened, page = {}, {}, false, 1
local status = "Ready"

local function blocked()
  local dead = plugin.get("deadmans")
  return dead and dead.is_active and dead.is_active() or false
end

local function audible(channel)
  return not prefs.muted and not blocked()
    and (channel == "test" or prefs.sounds[channel] == true)
end

local modified = false
local function save()
  if not modified then return end
  store.set(prefs)
  store.save()
  modified = false
end

local function clean(text)
  return (text:gsub("\27%[[0-9;?]*[ -/]*[@-~]", ""):gsub("%c", " "))
end

-- Session identifiers can be absolute paths. Only show the profile name,
-- and capture it before any queued delivery or foreground session switch.
local function source_name()
  local path = session and session.name and session.name() or ""
  return clean(path:gsub("\\", "/"):match("([^/]+)/?$") or "")
end

-- Remove the whole expired prefix before checking capacity or dispatching.
local function expire(now)
  while queue[1] and queue[1].expires <= now do
    table.remove(queue, 1)
    status = "Alert expired while busy"
  end
end

local function silence_pending(channel)
  for _, item in ipairs(queue) do
    if not channel or item.channel == channel then item.sound = false end
  end
end

function M.notify(channel, message)
  if not prefs.enabled then return false end
  local now = lera.time()
  expire(now)
  if #queue >= 16 then return false end
  -- Never replay a sound after the player returns or unmutes.
  queue[#queue + 1] = { channel = channel, text = clean(message), source = source_name(),
    sound = audible(channel), expires = now + 15 }
  return true
end

-- Run from our own timer so the helper belongs to this plugin even when
-- the original alert came from another plugin's callback.
local function pump()
  save()
  if not queue[1] then return end
  expire(lera.time())
  if not queue[1] then
    if opened then ui.dirty() end
    return
  end
  -- Deadman may clear before an earlier helper finishes.
  if blocked() then silence_pending() end
  if running then return end
  local item = queue[1]
  if not tool or not tool.run then
    queue = {}
    status = "Lera tool support required"
    return
  end
  local play = item.sound and audible(item.channel)
  running, status = true, "Sending"
  local title = clean(item.channel):upper()
  if item.source ~= "" then title = item.source .. " · " .. title end
  local id, err = tool.run("desktop_notify", {
    title, item.text, play and "sound" or "silent"
  }, { on_complete = function(result)
    running = false
    status = result.ok and "Sent" or "Helper failed"
    if not result.ok then print("[desktop] " .. status .. " (" .. result.status .. ")") end
    if opened then ui.dirty() end
  end })
  if not id then
    running = false
    if err == "a tool is still running" then return end
    status = "Helper unavailable"
    print("[desktop] " .. tostring(err))
  end
  table.remove(queue, 1)
end

local function change(action, channel)
  if action == "off" or action == "on" then
    prefs.enabled = action == "on"
    if not prefs.enabled then queue = {} end
  elseif action == "mute" or action == "unmute" then
    prefs.muted = action == "mute"
    if prefs.muted then silence_pending() end
  elseif action == "sound" and channel and channel ~= "" then
    prefs.sounds[channel] = not prefs.sounds[channel]
    if not prefs.sounds[channel] then silence_pending(channel) end
  elseif action == "test" then
    if not M.notify("test", "Desktop notifications are working.") then
      print("[desktop] Alerts disabled or queue full")
    end
    return
  else
    print("[desktop] /desktop [on|off|mute|unmute|sound <channel>|test]")
    return
  end
  modified = true
  ui.dirty()
end

local function channels()
  local sink = plugin.get("push_notify")
  return sink and sink.enabled_channels and sink.enabled_channels() or {}
end

function window.render(rect)
  local names = channels()
  local width, height = rect:w(), rect:h()
  local rows = math.max(1, height - 3)
  if #names > rows then rows = math.max(1, rows - 1) end
  local pages = math.max(1, math.ceil(#names / rows))
  local current = math.min(pages, math.max(1, page))
  local next_hits = {}
  local function put(x, y, text, color, callback)
    if x >= width or y >= height then return end
    ui.text_ansi(ui.rect(rect:x()+x, rect:y()+y, width-x, 1), color .. text .. "\27[0m")
    if callback then
      next_hits[#next_hits+1] = { x=x, y=y, last=math.min(width, x+#text), fn=callback }
    end
  end
  local cyan, dim, green, yellow = "\27[96m", "\27[90m", "\27[92m", "\27[93m"
  put(0, 0, prefs.enabled and "[Alerts ON]" or "[Alerts OFF]", cyan,
    function() change(prefs.enabled and "off" or "on") end)
  put(14, 0, prefs.muted and "[Unmute]" or "[Mute all]", cyan,
    function() change(prefs.muted and "unmute" or "mute") end)
  put(26, 0, "[Test]", cyan, function() change("test") end)
  put(34, 0, "[Close]", cyan, M.close)
  local ready = tool and tool.available and tool.available("desktop_notify")
  put(0, 1, not ready and "Register desktop_notify in the profile"
    or blocked() and "Deadman active - sounds paused"
    or prefs.muted and "All desktop sounds muted" or status, dim)
  put(0, 2, "Sound    Enabled push channels", dim)
  if #names == 0 then put(0, 3, "Check /pushn toggle or reload push_notify", yellow) end
  for i = 1, math.min(rows, #names - (current-1)*rows) do
    local name = names[(current-1)*rows + i]
    local on = prefs.sounds[name]
    put(0, i+2, (on and "[ ON ]   " or "[ OFF]   ") .. clean(name), on and green or dim,
      function() change("sound", name) end)
  end
  if pages > 1 then
    put(0, height-1, "[Prev]", cyan, function() page = math.max(1, current-1) end)
    put(8, height-1, "[Next]", cyan, function() page = math.min(pages, current+1) end)
    put(16, height-1, current .. "/" .. pages, dim)
  end
  if lera.render_pass() ~= "remote" then hits = next_hits end
end

function window.on_pointer(e)
  if e.kind ~= "down" or e.button ~= "left" then return false end
  for _, hit in ipairs(hits) do
    if e.y == hit.y and e.x >= hit.x and e.x < hit.last then
      hit.fn()
      ui.dirty()
      return true
    end
  end
  return false
end

function M.is_open() return opened end
function M.close()
  if opened then require("wm").popup.close() end
end
function M.open()
  if opened then return end
  page = 1
  -- Two borders, three controls/header rows and one row per channel.
  -- Reserve the bottom row for paging only when the list overflows.
  local height = 5 + math.max(1, math.min(15, #channels()))
  require("wm").popup.open(window, { title = "Desktop alerts", width = 44, height = height,
    on_close = function() opened, hits = false, {} end })
  opened = true
end

function M.on_load()
  store.load()
  prefs = store.get() or {}
  prefs.enabled = prefs.enabled ~= false
  prefs.sounds = prefs.sounds or {}
  queue, running = {}, false
  tick = timer.every(300, pump)
  command_id = command.register({
    name = "/desktop", accepts_args = true,
    usage = "/desktop [on|off|mute|unmute|sound <channel>|test]",
    summary = "Desktop alerts and per-channel sounds",
    handler = function(args)
      local action, name = (args or ""):match("^%s*(%S*)%s*(.-)%s*$")
      if action == "" then M.open() else change(action:lower(), name) end
    end,
  })
end

function M.on_unload()
  save()
  M.close()
  if tick then timer.cancel(tick) end
  if command_id then command.unregister(command_id) end
end

return M
