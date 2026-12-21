local active, busy, failure, limited, pump, popup, close, saved, size
local source = "/profiles/Livsfara/"
session = { name = function() return source end, active = function() return "Skuggis" end }
local calls, commands = {}, {}
local function noop() end
package.loaded.command = {
  register = function(spec) commands[spec.name] = spec.handler; return spec.name end,
  unregister = function(name) commands[name] = nil end,
}
package.loaded.wm = { popup = {
  open = function(w, opts) popup, close, size = w, opts.on_close, opts end,
  close = function() close() end,
} }
local plugins = { deadmans = { is_active = function() return active end } }
plugin = { get = function(n) return plugins[n] end }
local now = 100
lera = { render_pass = function() return "local" end, time = function() return now end }
ui = { dirty = noop, text_ansi = noop, rect = noop }
timer = { every = function(_, f) pump = f; return 42 end, cancel = noop }
store = { load = noop, save = noop, get = function() return saved end,
          set = function(v) saved = v end }
tool = {
  available = function() return true end,
  run = function(name, args, opts)
    assert(name == "desktop_notify")
    if busy then return nil, "a tool is still running" end
    calls[#calls+1] = args
    opts.on_complete({ok=true})
    return 1
  end,
}
push = { init = noop, set_rate_limit = noop, enabled = function() return true end,
  record_send = noop, is_rate_limited = function() return limited end,
  send = function() if not failure then return 1 end end,
  alert = function() return 2 end }
saved = { app_token="stub", user_key="stub", config={channels={tells={enabled=true}}} }
local p = dofile("generic/push_notify.lua")
plugins.push_notify = p
p.on_load()
saved = nil
local d = dofile("generic/desktop_notify.lua")
plugins.desktop_notify = d
d.on_load()
local cmd = commands["/desktop"]
cmd("")
assert(size.width == 44 and size.height == 7, "fit two channels plus controls and border")
popup.render({ x=function() return 0 end, y=function() return 0 end,
  w=function() return 50 end, h=function() return 20 end })
local function click(x,y)
  assert(popup.on_pointer({kind="down", button="left", x=x, y=y}))
end
local function tell(expected)
  local n = #calls
  assert(p.notify("tells", "\27[31mHello <there>"))
  pump()
  assert(#calls == n+1 and calls[n+1][3] == expected)
  assert(calls[n+1][2] == "Hello <there>")
end
tell("silent")
assert(calls[#calls][1] == "Livsfara · TELLS")
click(2,4) -- disconnect, tells
tell("sound")
click(15,0)
tell("silent")
cmd("unmute")
active = true
tell("silent")
active = false
tell("sound")
busy = true
assert(p.notify("tells", "late"))
pump()
source = [[C:\profiles\Skuggis]]
active, busy = true, false
pump()
assert(calls[#calls][3] == "silent")
assert(calls[#calls][1] == "Livsfara · TELLS")
active = false
cmd("sound disconnect")
p.on_disconnect()
pump()
assert(calls[#calls][1] == "Skuggis · DISCONNECT" and calls[#calls][3] == "sound")
local n = #calls
failure = true
assert(not p.notify("tells","rejected"))
failure, limited = false, true
assert(not p.notify("tells","limited"))
limited = false
assert(not p.notify("gossip","disabled"))
cmd("off")
assert(p.notify("tells","phone only"))
pump()
assert(#calls == n)
cmd("on")
-- A busy helper can outlast the entire period of silence.
local function delayed(mute, resume)
  busy = true
  assert(d.notify("tells", "waiting"))
  mute()
  pump()
  resume()
  busy = false
  pump()
  assert(calls[#calls][2] == "waiting" and calls[#calls][3] == "silent")
  tell("sound")
end
delayed(function() active = true end, function() active = false end)
delayed(function() cmd("sound tells") end, function() cmd("sound tells") end)

for i = 1,16 do assert(d.notify("tells", "old")) end
assert(not d.notify("tells", "overflow"))
now = now + 15
assert(d.notify("tells", "fresh"))
pump()
assert(calls[#calls][2] == "fresh")

local prefix = string.rep("a", 196)
assert(p.notify("tells", prefix .. "åland"))
pump()
assert(calls[#calls][2] == prefix .. "...", "truncate between UTF-8 characters")
n = #calls
d.on_unload()
d.on_load()
tell("sound")
p.on_user_input("")
assert(not p.notify("tells","grace"))
pump()
assert(#calls == n+1)
d.close()
local function render()
  popup.render({ x=function() return 0 end, y=function() return 0 end,
    w=function() return size.width-2 end, h=function() return size.height-2 end })
end
for i=1,10 do p.enable_channel("example"..i, true) end
d.open()
assert(size.width == 44 and size.height == 17)
render()
click(2,14) -- last of twelve channels
assert(saved.sounds.tells == false)
d.close()
for i=11,16 do p.enable_channel("example"..i, true) end
d.open()
assert(size.height == 20)
render()
click(9,17) -- next page
render()
click(2,6) -- eighteenth channel
assert(saved.sounds.tells == true)
print("Desktop notifications PASS")
