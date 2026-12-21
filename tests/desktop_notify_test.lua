local active, busy, failure, limited, pump, popup, close, saved
local source = "/profiles/Livsfara/"
session = { name = function() return source end, active = function() return "Skuggis" end }
local calls, commands = {}, {}
local function noop() end
package.loaded.command = {
  register = function(spec) commands[spec.name] = spec.handler; return spec.name end,
  unregister = function(name) commands[name] = nil end,
}
package.loaded.wm = { popup = {
  open = function(w, opts) popup, close = w, opts.on_close end,
  close = function() close() end,
} }
local plugins = { deadmans = { is_active = function() return active end } }
plugin = { get = function(n) return plugins[n] end }
lera = { render_pass = function() return "local" end, time = function() return 100 end }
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
d.on_unload()
d.on_load()
tell("sound")
p.on_user_input("")
assert(not p.notify("tells","grace"))
pump()
assert(#calls == n+1)
print("Desktop notifications PASS")
