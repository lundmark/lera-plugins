local active, failure, limited = false, false, false
local push_enabled, native_available, native_enabled = true, true, true
local send_error, send_reject, send_throws
local popup, close, size, saved
local source, now = "/profiles/Livsfara/", 100
local calls, commands, rendered, printed = {}, {}, {}, {}
local save_count = 0
local real_print = print

print = function(message) printed[#printed + 1] = tostring(message) end
session = { name = function() return source end, active = function() return "Skuggis" end }
package.loaded.command = {
  register = function(spec) commands[spec.name] = spec.handler; return spec.name end,
  unregister = function(name) commands[name] = nil end,
}
package.loaded.wm = { popup = {
  open = function(w, opts) popup, close, size = w, opts.on_close, opts end,
  close = function() close() end,
} }
local plugins = { deadmans = { is_active = function() return active end } }
plugin = { get = function(name) return plugins[name] end }
lera = { render_pass = function() return "local" end, time = function() return now end }
ui = {
  dirty = function() end,
  rect = function(...) return {...} end,
  text_ansi = function(_, text)
    rendered[#rendered + 1] = text:gsub("\27%[[0-9;?]*[ -/]*[@-~]", "")
  end,
}
store = {
  load = function() end,
  save = function() save_count = save_count + 1 end,
  get = function() return saved end,
  set = function(value) saved = value end,
}

local native = {
  available = function() return native_available end,
  enabled = function() return native_enabled end,
  pending = function() return 0 end,
  send = function(title, body, opts)
    if send_throws then error(send_throws) end
    if send_reject then return nil, send_error end
    local keys = 0
    for key in pairs(opts) do
      keys = keys + 1
      assert(key == "sound", "only the sound native option is expected")
    end
    assert(keys == 1 and type(opts.sound) == "boolean")
    calls[#calls + 1] = { title = title, body = body, opts = opts }
    return true
  end,
}
notify = native

push = {
  init = function() end,
  set_rate_limit = function() end,
  enabled = function() return push_enabled end,
  record_send = function() end,
  is_rate_limited = function() return limited end,
  send = function() if not failure then return 1 end end,
  alert = function() if not failure then return 2 end end,
}

saved = { app_token="stub", user_key="stub", config={channels={tells={enabled=true}}} }
local p = dofile("generic/push_notify.lua")
plugins.push_notify = p
p.on_load()
saved = nil
local d = dofile("generic/desktop_notify.lua")
plugins.desktop_notify = d
d.on_load()
local cmd = commands["/desktop"]

local function rect(width, height)
  return {
    x = function() return 0 end, y = function() return 0 end,
    w = function() return width end, h = function() return height end,
  }
end

local function render()
  rendered = {}
  popup.render(rect(size.width - 2, size.height - 2))
end

local function rendered_has(fragment)
  for _, line in ipairs(rendered) do
    if line:find(fragment, 1, true) then return true end
  end
  return false
end

local function click(x, y)
  assert(popup.on_pointer({kind="down", button="left", x=x, y=y}))
end

local function tell(expected_sound)
  local count = #calls
  assert(p.notify("tells", "\27[31mHello <there>"))
  assert(#calls == count + 1)
  local call = calls[#calls]
  assert(call.opts.sound == expected_sound)
  assert(call.body == "Hello <there>")
  return call
end

cmd("")
assert(size.width == 44 and size.height == 7, "fit two channels plus controls and border")
render()

local call = tell(false)
assert(call.title == "Livsfara · TELLS", "session profile labels the banner")
click(2, 4) -- disconnect, tells
assert(save_count == 1, "sound preference saved immediately")
tell(true)
click(15, 0)
tell(false)
printed = {}
cmd("test")
assert(#printed == 1 and calls[#calls].opts.sound == false,
  "master mute silences local tests")
cmd("unmute")
tell(true)
active = true
tell(false)
active = false
tell(true)

printed = {}
cmd("test")
assert(#printed == 1 and printed[1] == "[desktop] Test notification queued")
assert(calls[#calls].title == "Livsfara · TEST" and calls[#calls].opts.sound)
active = true
cmd("test")
assert(calls[#calls].opts.sound == false, "Deadman silences local tests")
active = false

source = [[C:\profiles\Skuggis]]
cmd("sound disconnect")
p.on_disconnect()
assert(calls[#calls].title == "Skuggis · DISCONNECT")
assert(calls[#calls].opts.sound == true)

local count = #calls
failure = true
assert(not p.notify("tells", "rejected"))
failure, limited = false, true
assert(not p.notify("tells", "limited"))
limited = false
assert(not p.notify("gossip", "disabled channel"))
push_enabled = false
assert(not p.notify("tells", "push disabled"))
push_enabled = true
p.on_user_input("")
assert(not p.notify("tells", "grace"))
assert(#calls == count, "rejected push requests are not mirrored")
now = now + 61

cmd("off")
assert(p.notify("tells", "phone only"))
assert(#calls == count, "desktop off leaves accepted phone pushes alone")
printed = {}
cmd("test")
assert(#printed == 1 and printed[1] == "[desktop] Desktop alerts disabled")
cmd("on")

local prefix = string.rep("a", 196)
assert(p.notify("tells", prefix .. "åland"))
assert(calls[#calls].body == prefix .. "...", "truncate between UTF-8 characters")

source = "/profiles/\27[31mLi\0v\n/"
assert(d.notify("te\27[32mll\0s\t", "a\0b\n\27[31mc"))
call = calls[#calls]
assert(call.title == "Li v  · TELL S ",
  "title strips ANSI and replaces controls: " .. string.format("%q", call.title))
assert(call.body == "a b c", "body strips ANSI and replaces controls")
assert(not call.title:find("%c") and not call.body:find("%c"))
source = ""
assert(d.notify("\0\n\t", "\0"))
assert(calls[#calls].title == "ALERT", "blank cleaned titles use a safe fallback")
assert(calls[#calls].body == " ")
source = "/profiles/Livsfara/"

notify = nil
count = #calls
local ok, reason = d.notify("tells", "older")
assert(not ok and reason:find("newer Lera", 1, true) and #calls == count)
render()
assert(rendered_has("Native notifications require a newer Lera build"))
printed = {}
cmd("test")
assert(#printed == 1 and printed[1]:find("newer Lera", 1, true),
  "missing API prints one clear test failure")

notify = native
native_available = false
ok, reason = d.notify("tells", "unavailable")
assert(not ok and reason == "Desktop notifications unavailable")
render()
assert(rendered_has("Desktop notifications unavailable"))
native_available = true
render()
assert(rendered_has("Queued") and not rendered_has("Desktop notifications unavailable"),
  "live availability recovery clears the readiness error from the popup")
native_available, native_enabled = true, false
ok, reason = d.notify("tells", "disabled")
assert(not ok and reason == "Desktop notifications disabled in Lera")
render()
assert(rendered_has("Desktop notifications disabled in Lera"))
native_enabled = true
render()
assert(rendered_has("Queued") and not rendered_has("Desktop notifications disabled in Lera"),
  "re-enabling native notifications clears the readiness error from the popup")

send_reject, send_error = true, "desktop notification queue full"
ok, reason = d.notify("tells", "full")
assert(not ok and reason == "Desktop notification failed: desktop notification queue full")
render()
assert(rendered_has(reason))
printed = {}
cmd("test")
assert(#printed == 1 and printed[1] == "[desktop] " .. reason,
  "native send rejection prints one clear test failure")
send_error = nil
ok, reason = d.notify("tells", "no reason")
assert(not ok and reason == "Desktop notification failed: unknown error",
  "native rejection without a reason uses the unknown error fallback")
send_reject, send_throws = false, "native\0failure\n"
ok, reason = d.notify("tells", "throw")
assert(not ok and not reason:find("%c"), "native errors are safe for the status line")
send_throws = nil

-- Mirrored failures print only when the failure changes; tests print exactly once.
send_reject, send_error = true, "mirror queue full"
printed = {}
assert(p.notify("tells", "mirror one"))
assert(#printed == 1 and printed[1] ==
  "[desktop] Desktop notification failed: mirror queue full")
assert(p.notify("tells", "mirror two"))
assert(#printed == 1, "repeated mirrored failures do not flood output")
send_error = "mirror backend stopped"
assert(p.notify("tells", "mirror changed"))
assert(#printed == 2 and printed[2] ==
  "[desktop] Desktop notification failed: mirror backend stopped")
printed = {}
cmd("test")
assert(#printed == 1 and printed[1] ==
  "[desktop] Desktop notification failed: mirror backend stopped",
  "/desktop test does not double-print a native failure")
send_reject, send_error = false, nil
assert(p.notify("tells", "mirror recovered"))

-- Preferences are saved on changes and survive unload/reload.
cmd("sound tells") -- off
cmd("mute")
cmd("off")
local saves_before_unload = save_count
d.on_unload()
assert(save_count == saves_before_unload + 1, "preferences saved on unload")
d.on_load()
cmd = commands["/desktop"]
cmd("")
render()
assert(rendered_has("Desktop alerts disabled"),
  "saved desktop off state overrides saved mute state after reload")
d.close()
cmd("on")
assert(d.notify("tells", "persisted"))
assert(calls[#calls].opts.sound == false, "master mute persists")
cmd("unmute")
assert(d.notify("tells", "still off"))
assert(calls[#calls].opts.sound == false, "per-channel sound persists")
cmd("sound tells")
assert(d.notify("tells", "back on"))
assert(calls[#calls].opts.sound == true)

-- Dynamic popup sizing and pagination still expose every channel toggle.
for i = 1, 10 do p.enable_channel("example" .. i, true) end
d.open()
assert(size.width == 44 and size.height == 17)
render()
click(2, 14) -- last of twelve channels: tells
assert(saved.sounds.tells == false)
d.close()
for i = 11, 16 do p.enable_channel("example" .. i, true) end
d.open()
assert(size.height == 20)
render()
assert(rendered_has("1/2"))
click(9, 17)
render()
assert(rendered_has("2/2"))
click(2, 6) -- eighteenth channel: tells
assert(saved.sounds.tells == true)
d.close()
d.on_unload()

print = real_print
print("Desktop notifications PASS")
