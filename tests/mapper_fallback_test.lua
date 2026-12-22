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
local saved, save_count = nil, 0
store = {
  load = function() end, get = function() return saved end,
  set = function(v) saved = v end, save = function() save_count = save_count + 1 end,
}
local ri = { id = nil, name = nil, area = nil, exits = {}, destinations = {} }
local room_callback
local roominfo = {
  room_id = function() return ri.id end, room = function() return ri.name end,
  area = function() return ri.area end, exits = function() return ri.exits end,
  exit_destinations = function() return ri.destinations end,
  is_synced = function() return ri.id ~= nil end,
  on_room_change = function(fn) room_callback = fn; return 1 end,
  off_room_change = function() end,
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

saved = {
  rooms = {
    ["1"] = { id = 1, name = "Legacy one", area = "Old", x = 0, y = 0,
      exits = {}, connections = {}, layer = "default", user_data = {} },
    ["2"] = { id = 2, name = "Legacy two", area = "Old", x = 2, y = 0,
      exits = {}, connections = {}, layer = "default", user_data = {} },
  },
  waypoints = {}, current_layer = "default",
}
_G.map = nil
ri.id, ri.name, ri.area, ri.exits, ri.destinations = 1, "Legacy one", "Old", {}, {}
local timer_callbacks, timer_cancelled, next_timer = {}, {}, 0
timer = {
  after = function(_, fn)
    next_timer = next_timer + 1
    timer_callbacks[next_timer] = fn
    return next_timer
  end,
  cancel = function(id) timer_cancelled[id] = true; return true end,
}
package.loaded.mapper = nil
mapper = require("mapper")
mapper.on_load()
local timer_after_load = next_timer
local saves_before_edits = save_count
assert(mapper.rename_room(1, "Legacy renamed"))
assert(mapper.set_room_area("Legacy area", 1))
assert(mapper.set_room_note("legacy note", 1))
assert(mapper.set_room_terrain("mud", 1))
check("legacy scalar edits are debounced", save_count == saves_before_edits,
  save_count - saves_before_edits)
check("legacy edits cancel and replace pending autosaves",
  timer_cancelled[timer_after_load] and timer_cancelled[timer_after_load + 1]
    and timer_cancelled[timer_after_load + 2] and timer_cancelled[timer_after_load + 3]
    and not timer_cancelled[next_timer], next_timer)
timer_callbacks[next_timer]()
check("debounced autosave persists the latest legacy state",
  save_count == saves_before_edits + 1
    and saved.rooms["1"].name == "Legacy renamed"
    and saved.rooms["1"].area == "Legacy area"
    and saved.rooms["1"].user_data.note == "legacy note"
    and saved.rooms["1"].terrain == "mud")
assert(mapper.undo())
assert(mapper.redo())
check("legacy field edit supports undo and redo", mapper.get_room(1).terrain == "mud")

assert(mapper.unplace_room(2))
check("legacy unplace clears coordinates", mapper.get_room(2).x == nil)
assert(mapper.undo())
assert(mapper.redo())
assert(mapper.undo())
check("legacy unplace round trip restores coordinates", mapper.get_room(2).x == 2)

local dug_ok, dug = mapper.dig_room("e", "Legacy dug", { oneway = true })
check("legacy dig creates and links a room", dug_ok and mapper.get_room(1).connections.e == dug.id)
assert(mapper.undo())
assert(mapper.redo())
check("legacy dig supports undo and redo", mapper.get_room(dug.id) ~= nil
  and mapper.get_room(1).connections.e == dug.id)
assert(mapper.delete_room(dug.id))
assert(mapper.undo())
check("legacy delete undo restores room and incoming link",
  mapper.get_room(dug.id) ~= nil and mapper.get_room(1).connections.e == dug.id)
assert(mapper.redo())

assert(mapper.rename_room(1, "Pending save"))
local pending_timer = next_timer
local saves_before_manual = save_count
assert(mapper.save())
check("manual save cancels pending autosave and persists immediately",
  timer_cancelled[pending_timer] and save_count == saves_before_manual + 1)
local saves_before_disconnect = save_count
output = {}
assert(mapper.on_disconnect())
check("disconnect saves legacy data immediately and quietly",
  save_count == saves_before_disconnect + 1
    and not table.concat(output, "\n"):find("[mapper] Saved", 1, true))
local saves_before_unload = save_count
output = {}
mapper.on_unload()
check("unload saves legacy data immediately without an extra Saved line",
  save_count == saves_before_unload + 1 and #output == 1
    and output[1] == "[mapper] Saved and unloaded")
timer = nil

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
