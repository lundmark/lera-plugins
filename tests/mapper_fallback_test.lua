-- Older Lera builds have no native map module; mapper keeps mapper.json behavior.
package.path = "3scapes/?.lua;generic/?.lua;" .. package.path

local failures = 0
local function check(name, ok, detail)
  if ok then print("CASE " .. name .. ": PASS") else
    failures = failures + 1
    print("CASE " .. name .. ": FAIL - " .. tostring(detail))
  end
end

_G.map = nil
lera = { time = function() return 1 end }
local saved
store = {
  load = function() end, get = function() return saved end,
  set = function(v) saved = v end, save = function() end,
}
local roominfo = {
  room_id = function() return nil end, is_synced = function() return false end,
  on_room_change = function() return 1 end, off_room_change = function() end,
}
plugin = { get = function(name) return name == "roominfo" and roominfo or nil end }
ui = { box = function() end, rect = function() return {} end, text = function() end }

local command_spec
local real_require = require
require = function(name)
  if name == "map" then error("module 'map' not found") end
  if name == "command" then return {
    register = function(spec) command_spec = spec; return 1 end,
    unregister = function() end,
  } end
  return real_require(name)
end

local output = {}
local real_print = print
print = function(...)
  local parts = {}
  for i = 1, select("#", ...) do parts[#parts + 1] = tostring(select(i, ...)) end
  output[#output + 1] = table.concat(parts, " ")
end

package.loaded.mapper = nil
local mapper = require("mapper")
mapper.on_load()
check("fallback reports store unavailable", mapper.store_available() == false,
  mapper.store_available())
check("fallback still writes mapper json", (function()
  mapper.save()
  return saved and saved.rooms ~= nil
end)(), saved)

output = {}
command_spec.handler("stats")
local expected = "map store unavailable (needs a Lera build with the native map module); using legacy mapper.json"
local count = 0
for _, line in ipairs(output) do if line:find(expected, 1, true) then count = count + 1 end end
check("stats prints one clear fallback line", count == 1, count)

print = real_print
if failures > 0 then os.exit(1) end
print("ALL PASS")
