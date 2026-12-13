-- Mapper ownership, async-store, and shared-id VR regression tests.
package.path = "tests/?.lua;tests/?/init.lua;3scapes/?.lua;generic/?.lua;" .. package.path

local fake_map = require("support.fake_map")
local failures = 0
local function check(name, ok, detail)
  if ok then print("CASE " .. name .. ": PASS") else
    failures = failures + 1
    print("CASE " .. name .. ": FAIL" .. (detail and (" - " .. tostring(detail)) or ""))
  end
end

local clock = 5000
lera = { time = function() return clock end }
local legacy_store
store = {
  load = function() end,
  get = function() return legacy_store end,
  set = function(value) legacy_store = value end,
  save = function() end,
}

local ri = { id = nil, name = nil, area = nil, exits = {}, destinations = {}, raw = nil }
local change_callback, info_callback
local roominfo = {
  room_id = function() return ri.id end,
  room = function() return ri.name end,
  area = function() return ri.area end,
  exits = function() return ri.exits end,
  exit_destinations = function() return ri.destinations end,
  info = function()
    return { room_id = ri.id, room = ri.name, area = ri.area, exits = ri.exits,
      raw = ri.raw }
  end,
  is_synced = function() return ri.id ~= nil end,
  on_room_change = function(fn) change_callback = fn; return 1 end,
  off_room_change = function() change_callback = nil; return true end,
  on_room_info = function(fn) info_callback = fn; return 2 end,
  off_room_info = function() info_callback = nil; return true end,
}
plugin = { get = function(name) return name == "roominfo" and roominfo or nil end }
ui = { box = function() end, rect = function(x, y, w, h)
  return { x = x, y = y, w = w, h = h }
end, text = function() end }

local command_spec
local command_stub = {
  register = function(spec) command_spec = spec; return 1 end,
  unregister = function() return true end,
}
local real_require = require
require = function(name)
  if name == "command" then return command_stub end
  if name == "map" then
    if type(_G.map) == "table" then return _G.map end
    error("module 'map' not found")
  end
  return real_require(name)
end

local function load_mapper(native, require_without_map)
  ri.id, ri.name, ri.area, ri.exits, ri.destinations, ri.raw = nil, nil, nil, {}, {}, nil
  change_callback, info_callback, command_spec = nil, nil, nil
  package.loaded.mapper = nil
  if require_without_map then _G.map = nil else _G.map = native end
  local mapper = require("mapper")
  if require_without_map then _G.map = native end
  mapper.on_load()
  return mapper
end

local function enter(id, name, exits, destinations, area, raw)
  local old = ri.name
  ri.id, ri.name, ri.exits = id, name, exits or {}
  ri.destinations, ri.area, ri.raw = destinations or {}, area, raw
  if info_callback then info_callback(roominfo.info())
  elseif change_callback then change_callback(name, old) end
end

-- The native module may appear after mapper.lua was required.
local native = fake_map.new()
local mapper = load_mapper(native, true)
check("native map is resolved at on_load", mapper.store_available() == true)
enter(10, "Late native room", {}, {}, "Late")
check("late native map receives writes", native.room_by_ext("10") ~= nil)

native = fake_map.new()
mapper = load_mapper(nil)
_G.map = native
enter(11, "Later still", {}, {}, "Late")
check("native map is resolved on first use after on_load",
  mapper.store_available() and native.room_by_ext("11") ~= nil)

-- Foreign records are readable working state, never mapper write targets.
native = fake_map.new()
native.meta_set("plugin.mapper.legacy_imported", "1")
local foreign = assert(native.add_room({ ext_id = "40", name = "Foreign name",
  area = "Foreign", x = 7, y = 8, z = 9, last_seen = 123,
  user_data = { owner = "someone-else" } }))
assert(native.add_exit(foreign, "n", { to_ext = "41" }))
mapper = load_mapper(native)
local before = native.get_room(foreign)
enter(40, "Fresh MUD name", {"s"}, {s = 42}, "Changed")
local after = native.get_room(foreign)
check("foreign room fields are untouched", after.name == before.name
  and after.area == before.area and after.last_seen == before.last_seen)
check("foreign room position is untouched", after.x == 7 and after.y == 8 and after.z == 9)
check("foreign room exits are untouched", after.exits.n ~= nil and after.exits.s == nil)
check("foreign room still updates working state",
  mapper.get_room(40) and mapper.get_room(40).name == "Fresh MUD name")

-- Owned rooms authoritatively mirror the MUD exit set, including exits another
-- client inserted after mapper first claimed the room.
native = fake_map.new()
native.meta_set("plugin.mapper.legacy_imported", "1")
local owned = assert(native.add_room({ ext_id = "50", name = "Owned", x = 0, y = 0, z = 0,
  user_data = { mapper = { layer = "default" } } }))
assert(native.add_exit(owned, "n", { to_ext = "51" }))
assert(native.add_exit(owned, "portal", { to_ext = "999" }))
mapper = load_mapper(native)
enter(50, "Owned", {"n"}, {n = 51}, nil)
after = native.get_room(owned)
check("owned room removes every absent stored exit",
  after.exits.n ~= nil and after.exits.portal == nil)

-- Layer updates replace only mapper's nested data, preserving other owners.
native = fake_map.new()
native.meta_set("plugin.mapper.legacy_imported", "1")
owned = assert(native.add_room({ ext_id = "60", name = "Layered", x = 1, y = 2, z = 0,
  user_data = { mapper = { layer = "default", keep = "yes" }, other = { token = 7 } } }))
mapper = load_mapper(native)
mapper.export().rooms[60].layer = "upper"
enter(60, "Layered", {}, {}, nil)
after = native.get_room(owned)
check("owned save refreshes mapper layer and z",
  after.user_data.mapper.layer == "upper" and after.z == 1,
  after.user_data.mapper.layer .. "/" .. tostring(after.z))
check("owned save preserves unrelated user_data",
  after.user_data.other.token == 7 and after.user_data.mapper.keep == "yes")
mapper.on_unload()
mapper = load_mapper(native)
check("reload derives updated layer", mapper.get_room(60).layer == "upper",
  mapper.get_room(60) and mapper.get_room(60).layer)

-- The ownership index makes all area-less owned rooms enumerable beyond find's
-- fixed 500-row cap.
native = fake_map.new()
native.meta_set("plugin.mapper.legacy_imported", "1")
local owned_exts = {}
for i = 1, 502 do
  local ext = tostring(20000 + i)
  owned_exts[#owned_exts + 1] = ext
  assert(native.add_room({ ext_id = ext, name = "Indexed " .. i,
    user_data = { mapper = { layer = "default" } } }))
end
native.meta_set("plugin.mapper.owned_room_ext_ids", table.concat(owned_exts, ","))
mapper = load_mapper(native)
check("owned area-less room beyond find cap hydrates", mapper.get_room(20502) ~= nil)

-- Identical snapshots should poll the writer once but perform no native graph
-- round trips and must never flush per room.
native = fake_map.new()
mapper = load_mapper(native)
enter(70, "Stable", {"n"}, {n = 71}, "Calls")
local calls = {}
for k, v in pairs(native._calls) do calls[k] = v end
enter(70, "Stable", {"n"}, {n = 71}, "Calls")
check("unchanged room skips upsert", native._calls.upsert_room == calls.upsert_room)
check("unchanged room skips position write", native._calls.set_position == calls.set_position)
check("unchanged exits skip native diff read", native._calls.exits == calls.exits)
check("unchanged exits skip writes", native._calls.add_exit == calls.add_exit
  and native._calls.remove_exit == calls.remove_exit)
check("room writes never flush", native._calls.flush == 0, native._calls.flush)
check("async error is polled once per snapshot",
  native._calls.last_error == calls.last_error + 1, native._calls.last_error)

-- A changed snapshot on the same ID is learned as shared-ID VR. Cleanup is
-- ownership-safe: owned target and owned inbound edge go, foreign inbound stays.
native = fake_map.new()
native.meta_set("plugin.mapper.legacy_imported", "1")
local shared = assert(native.add_room({ ext_id = "80", name = "VR one", x = 0, y = 0, z = 0,
  user_data = { mapper = { layer = "default" } } }))
local owned_from = assert(native.add_room({ ext_id = "81", name = "Owned from", x = 1, y = 0, z = 0,
  user_data = { mapper = { layer = "default" } } }))
local foreign_from = assert(native.add_room({ ext_id = "foreign", name = "Foreign from" }))
assert(native.add_exit(owned_from, "w", { to = shared }))
assert(native.add_exit(foreign_from, "e", { to = shared }))
native.meta_set("plugin.mapper.owned_room_ext_ids", "80,81")
mapper = load_mapper(native)
enter(80, "VR one", {"n"}, {n = 80}, "VR")
enter(80, "VR two", {"s"}, {s = 80}, "VR")
check("changed same-id snapshot is learned", mapper.is_unmappable({ id = 80,
  name = "anything", exits = {} }) == true)
check("learned shared-id owned room is removed", native.room_by_ext("80") == nil)
check("owned inbound exit to learned id is removed", native.get_room(owned_from).exits.w == nil)
check("foreign inbound exit is untouched", native.get_room(foreign_from).exits.e ~= nil)
check("learned VR clears positioning anchor", mapper.current_room() == nil)
check("learned ids persist in map metadata",
  (native.meta_get("plugin.mapper.shared_id_rooms") or ""):find("80", 1, true) ~= nil)

mapper.on_unload()
mapper = load_mapper(native)
check("learned shared id survives reload", mapper.is_unmappable({ id = 80,
  name = "VR three", exits = {} }) == true)

-- Same snapshot (ordinary re-entry or failed movement) is not evidence, while
-- unique-ID VR rooms remain ordinary map records.
enter(90, "Ordinary", {"n"}, {n = 91}, "VR")
enter(90, "Ordinary", {"n"}, {n = 91}, "VR")
check("same snapshot is not learned", mapper.is_unmappable({ id = 90,
  name = "Ordinary", exits = {"n"} }) == false)
enter(91, "Unique VR", {"s"}, {s = 90}, "VR")
check("unique-id VR room maps normally", native.room_by_ext("91") ~= nil)

enter(200, "Repeated first", {"e"}, {e = 201}, "VR")
enter(201, "Bridge", {"w", "e"}, {w = 200, e = 200}, "VR")
enter(200, "Repeated elsewhere", {"w"}, {w = 201}, "VR")
check("changed re-entry at a different predicted grid cell is learned",
  mapper.is_unmappable({ id = 200, name = "again", exits = {} }) == true)

-- The future authoritative flag uses the same predicate/cleanup path.
enter(92, "Flagged VR", {}, {}, "VR", { no_explorer = true })
check("GMCP no_explorer is unmappable", mapper.get_room(92) == nil
  and native.room_by_ext("92") == nil)

-- Commands expose and forget learned IDs.
local output, real_print = {}, print
print = function(...)
  local parts = {}
  for i = 1, select("#", ...) do parts[#parts + 1] = tostring(select(i, ...)) end
  output[#output + 1] = table.concat(parts, " ")
end
command_spec.handler("vr")
command_spec.handler("vr forget 80")
print = real_print
check("map vr lists learned id", table.concat(output, "\n"):find("80", 1, true) ~= nil)
check("map vr forget unlearns id", mapper.is_unmappable({ id = 80,
  name = "VR again", exits = {} }) == false)

-- Legacy mode persists the learned set in mapper.json and restores it.
legacy_store = nil
mapper = load_mapper(nil)
enter(95, "Legacy generated one", {"n"}, {n = 95}, "VR")
enter(95, "Legacy generated two", {"s"}, {s = 95}, "VR")
check("legacy shared id is saved", legacy_store
  and (legacy_store.shared_id_rooms or ""):find("95", 1, true) ~= nil)
mapper.on_unload()
mapper = load_mapper(nil)
check("legacy shared id survives reload", mapper.is_unmappable({ id = 95,
  name = "Legacy generated", exits = {} }) == true)
legacy_store = nil

-- Error streaks are independent per write path; async writer errors have their
-- own retained slot and only a changed error is printed again.
native = fake_map.new()
mapper = load_mapper(native)
local printed = {}
real_print = print
print = function(...)
  local parts = {}
  for i = 1, select("#", ...) do parts[#parts + 1] = tostring(select(i, ...)) end
  printed[#printed + 1] = table.concat(parts, " ")
end
local original_upsert = native.upsert_room
native.upsert_room = function() return nil, "room denied" end
enter(100, "Errors", {}, {}, "Errors")
native.upsert_room = original_upsert
enter(100, "Errors", {}, {}, "Errors")
local original_waypoint = native.set_waypoint
native.set_waypoint = function() return nil, "waypoint denied" end
mapper.set_waypoint("broken")
native.set_waypoint = original_waypoint
native._set_last_error("writer failed")
enter(100, "Errors", {}, {}, "Errors")
enter(100, "Errors", {}, {}, "Errors")
native._set_last_error("writer failed again")
enter(100, "Errors", {}, {}, "Errors")
print = real_print
local errors = mapper.stats().store_errors or {}
check("room and waypoint errors are retained separately",
  errors.room_write == "room denied" and errors.waypoint == "waypoint denied")
check("async writer error is retained separately", errors.async_writer == "writer failed again")
local joined = table.concat(printed, "\n")
check("independent paths each report", joined:find("room denied", 1, true)
  and joined:find("waypoint denied", 1, true) and joined:find("writer failed", 1, true))

native.upsert_room = function() return nil, "virtual path denied" end
check("virtual path failure is retained", mapper.mark_virtual(100) == false
  and mapper.stats().store_errors.virtual_mark == "virtual path denied")
native.upsert_room = original_upsert

legacy_store = { rooms = "malformed" }
native = fake_map.new()
native.import_legacy = function() return nil, "migration denied" end
mapper = load_mapper(native)
check("migration failure is retained separately",
  mapper.stats().store_errors.migration == "migration denied")
legacy_store = nil

-- A pathological clear page cannot spin forever when deletion makes no
-- progress; the derived bound must trip before this test's safety fuse.
native = fake_map.new()
native.meta_set("plugin.mapper.legacy_imported", "1")
owned = assert(native.add_room({ ext_id = "110", name = "Stuck",
  user_data = { mapper = { layer = "default" } } }))
native.meta_set("plugin.mapper.owned_room_ext_ids", "110")
mapper = load_mapper(native)
native.delete_room = function() return true end
local original_find = native.find
local find_calls = 0
native.find = function(filters)
  find_calls = find_calls + 1
  if find_calls > 20 then return nil, "test safety fuse" end
  return original_find(filters)
end
check("bounded clear reports no-progress failure", mapper.clear() == false
  and find_calls <= 10 and tostring((mapper.stats().store_errors or {}).clear):find("progress"),
  find_calls)

if failures > 0 then
  print(failures .. " FAILURE(S)")
  os.exit(1)
end
print("ALL PASS")
