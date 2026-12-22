-- Optional native desktop mirror for accepted push_notify messages. No raw
-- text triggers or credentials; Lera owns the non-blocking delivery worker.
local M = { name = "desktop_notify", version = "1.0", priority = 51 }
M.window_launcher = { label = "Desktop alerts", compact_label = "Alerts", order = 70 }

local command = require("command")
local prefs, command_id
local window, hits, opened, page = {}, {}, false, 1
local status = "Ready"
local last_error

local function clean(text)
  return (tostring(text or ""):gsub("\27%[[0-9;?]*[ -/]*[@-~]", ""):gsub("%c", " "))
end

local function blocked()
  local dead = plugin.get("deadmans")
  return dead and dead.is_active and dead.is_active() or false
end

local function audible(channel)
  return not prefs.muted and not blocked()
    and (channel == "test" or prefs.sounds[channel] == true)
end

local function save()
  store.set(prefs)
  store.save()
end

local function native_ready()
  if type(notify) ~= "table" or type(notify.send) ~= "function"
      or type(notify.available) ~= "function" or type(notify.enabled) ~= "function" then
    return false, "Native notifications require a newer Lera build"
  end
  local checked, available = pcall(notify.available)
  if not checked then return false, "Could not check native notifications" end
  if not available then return false, "Desktop notifications unavailable" end
  local read, enabled = pcall(notify.enabled)
  if not read then return false, "Could not read native notification settings" end
  if not enabled then return false, "Desktop notifications disabled in Lera" end
  return true
end

-- Session identifiers can be absolute paths. Only show the profile name and
-- capture it at submission time, before any foreground session switch.
local function source_name()
  local path = session and session.name and session.name() or ""
  local source = clean(path:gsub("\\", "/"):match("([^/]+)/?$") or "")
  return source:find("%S") and source or ""
end

local function title_for(channel)
  local label = clean(channel):upper()
  if not label:find("%S") then label = "ALERT" end
  local source = source_name()
  local title = source ~= "" and (source .. " · " .. label) or label
  title = clean(title)
  return title:find("%S") and title or "ALERT"
end

local function failed(reason, quiet)
  if not quiet and reason ~= last_error then print("[desktop] " .. reason) end
  last_error = reason
  if opened then ui.dirty() end
  return false, reason
end

function M.notify(channel, message, quiet)
  if not prefs.enabled then
    if opened then ui.dirty() end
    return false, "Desktop alerts disabled"
  end
  local ready, reason = native_ready()
  if not ready then return failed(reason, quiet) end

  local ok, accepted, err = pcall(notify.send, title_for(channel), clean(message), {
    sound = audible(channel),
  })
  if not ok then
    status = "Desktop notification failed: " .. clean(accepted)
    return failed(status, quiet)
  end
  if not accepted then
    status = "Desktop notification failed: " .. clean(err or "unknown error")
    return failed(status, quiet)
  end
  status = "Queued"
  last_error = nil
  if opened then ui.dirty() end
  return true
end

local function change(action, channel)
  if action == "off" or action == "on" then
    prefs.enabled = action == "on"
    status, last_error = "Ready", nil
  elseif action == "mute" or action == "unmute" then
    prefs.muted = action == "mute"
  elseif action == "sound" and channel and channel ~= "" then
    prefs.sounds[channel] = not prefs.sounds[channel]
  elseif action == "test" then
    local ok, reason = M.notify("test", "Desktop notifications are working.", true)
    if ok then
      print("[desktop] Test notification queued")
    else
      print("[desktop] " .. reason)
    end
    return
  else
    print("[desktop] /desktop [on|off|mute|unmute|sound <channel>|test]")
    return
  end
  save()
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
  local ready, native_status = native_ready()
  put(0, 1, not ready and native_status
    or not prefs.enabled and "Desktop alerts disabled"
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
  prefs.muted = prefs.muted == true
  prefs.sounds = type(prefs.sounds) == "table" and prefs.sounds or {}
  status, last_error = "Ready", nil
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
  if command_id then command.unregister(command_id) end
end

return M
