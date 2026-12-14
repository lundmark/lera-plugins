-- Older Lera builds have no native map module; mapper keeps mapper.json behavior.
package.path = "tests/?.lua;tests/?/init.lua;3scapes/?.lua;generic/?.lua;" .. package.path
local plugin_require = dofile("tests/support/plugin_require.lua")

local fake_map = require("support.fake_map")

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
local map_require_calls = 0
local sandbox_require = plugin_require.test_env(nil, {
  command = {
    register = function(spec) command_spec = spec; return 1 end,
    unregister = function() end,
  },
})
require = function(name)
  if name == "map" then map_require_calls = map_require_calls + 1 end
  return sandbox_require(name)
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
local require_calls_after_load = map_require_calls
local fallback_available = mapper.store_available()
mapper.store_available()
check("fallback reports store unavailable", fallback_available == false,
  fallback_available)
check("missing native module is not required again within a load",
  map_require_calls == require_calls_after_load, map_require_calls - require_calls_after_load)
mapper.on_load()
check("on_load retries missing native module once",
  map_require_calls == require_calls_after_load + 1,
  map_require_calls - require_calls_after_load)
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

-- A module can exist while its lazy database open fails. The mapper probes
-- stats during load, reports one reason, and uses mapper.json for the session.
saved = {
  rooms = {
    ["77"] = { id = 77, name = "Legacy fallback", x = 9, y = -4,
      exits = {}, connections = {}, layer = "default" },
  },
  waypoints = {},
}
local broken = fake_map.new()
broken.stats = function() return nil, "database unavailable" end
_G.map = broken
package.loaded.mapper = nil
output = {}
mapper = require("mapper")
mapper.on_load()
local unavailable = "[mapper] map store unavailable (database unavailable); using legacy mapper.json"
count = 0
for _, line in ipairs(output) do if line == unavailable then count = count + 1 end end
check("failed stats disables native store", mapper.store_available() == false,
  mapper.store_available())
check("failed stats reports one fallback line", count == 1, count)
check("failed stats loads legacy mapper json",
  mapper.get_room(77) and mapper.get_room(77).x == 9,
  mapper.get_room(77) and mapper.get_room(77).x)

-- A successful stats probe does not make later metadata reads infallible.
-- Treat nil,error as a native load failure rather than silently losing the
-- ownership index that protects shared-store rooms during clear.
local broken_meta = fake_map.new()
broken_meta.meta_get = function() return nil, "metadata unavailable" end
_G.map = broken_meta
package.loaded.mapper = nil
output = {}
mapper = require("mapper")
mapper.on_load()
unavailable = "[mapper] map store unavailable (metadata unavailable); using legacy mapper.json"
count = 0
for _, line in ipairs(output) do if line == unavailable then count = count + 1 end end
check("failed metadata read disables native store", mapper.store_available() == false,
  mapper.store_available())
check("failed metadata read reports one fallback line", count == 1, count)
check("failed metadata read loads legacy mapper json",
  mapper.get_room(77) and mapper.get_room(77).x == 9,
  mapper.get_room(77) and mapper.get_room(77).x)

local late_meta = fake_map.new()
local original_meta_get = late_meta.meta_get
local meta_reads = 0
late_meta.meta_get = function(key)
  meta_reads = meta_reads + 1
  if meta_reads == 3 then return nil, "current layer unavailable" end
  return original_meta_get(key)
end
_G.map = late_meta
package.loaded.mapper = nil
output = {}
mapper = require("mapper")
mapper.on_load()
unavailable = "[mapper] map store unavailable (current layer unavailable); using legacy mapper.json"
count = 0
for _, line in ipairs(output) do if line == unavailable then count = count + 1 end end
check("late hydration failure disables native store", mapper.store_available() == false,
  mapper.store_available())
check("late hydration failure reports one fallback line", count == 1, count)
check("late hydration failure does not expose a partial native map",
  mapper.get_room(77) and mapper.get_room(77).x == 9,
  mapper.get_room(77) and mapper.get_room(77).x)

mapper.on_unload()
check("legacy unload still reports its save",
  output[#output] == "[mapper] Saved and unloaded", output[#output])

print = real_print
if failures > 0 then os.exit(1) end
print("ALL PASS")
