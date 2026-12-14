-- damage_tracker runtime-global regression. Run from the repository root.
package.path = "3scapes/?.lua;generic/?.lua;" .. package.path

local failures = 0
local function check(name, ok, detail)
  if ok then print("CASE " .. name .. ": PASS")
  else
    failures = failures + 1
    print("CASE " .. name .. ": FAIL" .. (detail and (" - " .. tostring(detail)) or ""))
  end
end

store = {
  load = function() end, get = function() return nil end,
  set = function() end, save = function() end,
}
trigger = { add = function() return "damage-trigger" end, remove = function() end }
plugin = { get = function() return nil end }
ui = {
  dirty = function() end, rect = function() return nil end,
  text_ansi = function() end,
}

local command_spec
package.loaded["command"] = {
  register = function(spec) command_spec = spec return "damage-command" end,
  unregister = function() return true end,
}
local popup_window
package.loaded["wm"] = { popup = {
  is_open = function() return false end,
  open = function(window) popup_window = window end,
  close = function() end,
} }

local damage = require("damage_tracker")
damage.on_load()
damage.open()
check("damage tracker opens its public popup", popup_window ~= nil)
check("damage tracker registers /dt", command_spec and command_spec.name == "/dt")

-- Rendering the initial Average line calls comma(). A sandbox-like _G guard
-- turns the pre-fix leak into an immediate, explicit test failure.
local old_global_mt = getmetatable(_G)
rawset(_G, "k", nil)
setmetatable(_G, { __newindex = function(t, key, value)
  if key == "k" then error("attempted global write: k", 0) end
  if old_global_mt and old_global_mt.__newindex then
    return old_global_mt.__newindex(t, key, value)
  end
  rawset(t, key, value)
end })
local render_ok, render_error = pcall(function()
  popup_window.render({
    x = function() return 0 end, y = function() return 0 end,
    w = function() return 80 end, h = function() return 20 end,
  })
end)
setmetatable(_G, old_global_mt)
check("comma formatting does not write global k",
  render_ok and rawget(_G, "k") == nil, render_error)
rawset(_G, "k", nil)

damage.on_unload()
print(failures == 0 and "ALL DAMAGE_TRACKER TESTS PASSED"
  or (failures .. " DAMAGE_TRACKER TEST(S) FAILED"))
os.exit(failures == 0 and 0 or 1)
