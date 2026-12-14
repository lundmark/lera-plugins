-- Native map-store integration tests for the mapper plugin.
package.path = "tests/?.lua;tests/?/init.lua;3scapes/?.lua;generic/?.lua;" .. package.path

local fake_map = require("support.fake_map")
local failures = 0
local function check(name, ok, detail)
  if ok then
    print("CASE " .. name .. ": PASS")
  else
    failures = failures + 1
    print("CASE " .. name .. ": FAIL" .. (detail and (" - " .. tostring(detail)) or ""))
  end
end

local clock = 1000
lera = { time = function() return clock end }
local legacy_store
store = {
  load = function() end,
  get = function() return legacy_store end,
  set = function(value) legacy_store = value end,
  save = function() end,
}

local ri = { id = nil, name = nil, area = nil, exits = {}, destinations = {} }
local callbacks = {}
local roominfo = {
  room_id = function() return ri.id end,
  room = function() return ri.name end,
  area = function() return ri.area end,
  exits = function() return ri.exits end,
  exit_destinations = function() return ri.destinations end,
  is_synced = function() return ri.id ~= nil end,
  on_room_change = function(fn) callbacks[#callbacks + 1] = fn; return #callbacks end,
  off_room_change = function() return true end,
}
plugin = { get = function(name) return name == "roominfo" and roominfo or nil end }
ui = {
  box = function() end,
  rect = function(x, y, w, h) return { x = x, y = y, w = w, h = h } end,
  text = function() end,
}

local command_stub = { register = function() return 1 end, unregister = function() end }
local real_require = require
require = function(name)
  if name == "command" then return command_stub end
  if name == "map" then
    if type(_G.map) == "table" then return _G.map end
    error("module 'map' not found")
  end
  return real_require(name)
end

local function load_mapper(native)
  _G.map = native
  callbacks = {}
  package.loaded.mapper = nil
  local mapper = require("mapper")
  mapper.on_load()
  return mapper
end

local function enter(id, name, exits, destinations, area)
  local old = ri.name
  ri.id, ri.name, ri.exits = id, name, exits or {}
  ri.destinations, ri.area = destinations or {}, area
  for _, fn in ipairs(callbacks) do fn(name, old) end
end

-- Rooms, positions and exits are committed during each room-change callback.
local native = fake_map.new()
local mapper = load_mapper(native)
enter(100, "Town square", {"n"}, {n = 101}, "Town")
clock = clock + 1
enter(101, "North street", {"s", "e"}, {s = 100, e = 102}, "Town")

local sid100, sid101 = native.room_by_ext("100"), native.room_by_ext("101")
local stored100 = sid100 and native.get_room(sid100)
local stored101 = sid101 and native.get_room(sid101)
check("first room written immediately", stored100 and stored100.name == "Town square")
check("second room written immediately", stored101 and stored101.name == "North street")
check("positions written incrementally", stored101 and stored100
  and stored101.x == stored100.x and stored101.y == stored100.y - 1,
  stored101 and (stored101.x .. "," .. stored101.y))
check("resolved exit written by external id",
  stored100 and stored100.exits.n and stored100.exits.n.to == sid101)
check("unvisited destination kept as store stub",
  stored101 and stored101.exits.e and stored101.exits.e.to_ext_id == "102")
check("mapper write version advances", mapper.store_version() > 0,
  mapper.store_version())

enter(101, "North street", {"s"}, {s = 100}, "Town")
stored101 = native.get_room(sid101)
check("removed GMCP exit is removed from store",
  stored101.exits.e == nil and stored101.exits.s.to == sid100)

mapper.set_waypoint("north")
check("waypoint uses native map store", native.get_waypoint("north") == sid101)
mapper.mark_virtual(101)
check("virtual flag uses native room flags", native.get_room(sid101).flags == native.FLAG_VIRTUAL)
mapper.unmark_virtual(101)
check("unvirtual clears only the native virtual flag", native.get_room(sid101).flags == 0)

-- Requiring a fresh plugin instance against the same fake store reconstructs
-- the legacy public room shapes without relying on mapper.json.
local version_before_reload = mapper.store_version()
mapper.on_unload()
mapper = load_mapper(native)
local reloaded = mapper.get_room(101)
check("store-backed room survives plugin reload",
  reloaded and reloaded.id == 101 and reloaded.connections.s == 100,
  reloaded and reloaded.name)
check("absence of legacy data is marked and not rechecked",
  native._calls.import_legacy == 1, native._calls.import_legacy)
check("store-backed waypoint survives plugin reload",
  mapper.get_waypoint("north") and mapper.get_waypoint("north").id == 101)
check("store write version is unique across reload",
  mapper.store_version() ~= version_before_reload,
  mapper.store_version() .. " vs " .. version_before_reload)

native.meta_set("legacy.current_layer", "upper")
native.meta_set("legacy_layers", "old mappings")
mapper.clear()
check("clear removes plugin-owned native rooms",
  native.room_by_ext("100") == nil and native.room_by_ext("101") == nil)
check("clear removes native waypoints", native.get_waypoint("north") == nil)
check("clear removes legacy layer metadata",
  native.meta_get("legacy.current_layer") == nil
    and native.meta_get("legacy_layers") == nil)
check("clear keeps import completed to prevent old data returning",
  native.meta_get("plugin.mapper.legacy_imported") == "1",
  native.meta_get("plugin.mapper.legacy_imported"))

-- "Unavailable" from the native importer is ambiguous: an absent file and a
-- present file the importer could not decode both return it. A snapshot that
-- did find legacy data makes the latter retryable and visible.
legacy_store = { rooms = "malformed" }
native = fake_map.new()
local import_attempts = 0
native.import_legacy = function()
  import_attempts = import_attempts + 1
  return nil, "legacy mapper data is unavailable"
end
local migration_output = {}
local migration_real_print = print
print = function(...)
  local parts = {}
  for i = 1, select("#", ...) do parts[#parts + 1] = tostring(select(i, ...)) end
  migration_output[#migration_output + 1] = table.concat(parts, " ")
end
mapper = load_mapper(native)
mapper.on_unload()
mapper = load_mapper(native)
print = migration_real_print
local migration_failures = 0
for _, line in ipairs(migration_output) do
  if line == "[mapper] legacy import failed: legacy mapper data is unavailable; will retry next load" then
    migration_failures = migration_failures + 1
  end
end
check("failed present legacy import is not marked complete",
  native.meta_get("plugin.mapper.legacy_imported") == nil,
  native.meta_get("plugin.mapper.legacy_imported"))
check("failed present legacy import reports each retry clearly",
  migration_failures == 2, migration_failures)
check("failed present legacy import retries on reload", import_attempts == 2,
  import_attempts)
legacy_store = nil

-- No-argument import reads the mapper plugin store. Completion metadata keeps
-- subsequent loads from needlessly invoking even the idempotent importer.
ri.id, ri.name = nil, nil
local legacy = {
  rooms = {
    ["201"] = { id = 201, name = "Legacy start", area = "Old Town",
      exits = {"n"}, connections = {n = 202}, x = 4, y = -2,
      layer = "default", last_seen = 900 },
    ["202"] = { id = 202, name = "Legacy upper", area = "Old Town",
      exits = {"s"}, connections = {s = 201}, x = 4, y = -3,
      layer = "upper", last_seen = 901 },
  },
  current_layer = "upper",
  waypoints = { home = 201 },
}
native = fake_map.new({ legacy = legacy })
mapper = load_mapper(native)
check("legacy mapper table imported", native.room_by_ext("201") ~= nil)
check("legacy import completion recorded",
  native.meta_get("plugin.mapper.legacy_imported") == "1",
  native.meta_get("plugin.mapper.legacy_imported"))
check("imported room exposed through public API",
  mapper.get_room(201) and mapper.get_room(201).layer == "default")
check("imported waypoint exposed through public API",
  mapper.get_waypoint("home") and mapper.get_waypoint("home").id == 201)
check("legacy importer called once", native._calls.import_legacy == 1,
  native._calls.import_legacy)

mapper.on_unload()
mapper = load_mapper(native)
check("completed import is not rerun", native._calls.import_legacy == 1,
  native._calls.import_legacy)
check("idempotent reload keeps one copy", native.stats().rooms == 2,
  native.stats().rooms)

-- Viewport reads are one neighbourhood query, exclude nearby disconnected
-- fragments, and expose the same query-room shape as the native C module.
ri.id, ri.name = nil, nil
native = fake_map.new()
local center = assert(native.add_room({ ext_id = "901", name = "Center",
  area = "Connected", x = 0, y = 0, z = 0 }))
local east = assert(native.add_room({ ext_id = "902", name = "East",
  area = "Connected", x = 1, y = 0, z = 0 }))
local isolated = assert(native.add_room({ ext_id = "903", name = "Isolated",
  area = "Connected", x = 0, y = 1, z = 0 }))
assert(native.add_exit(center, "e", { to = east }))
mapper = load_mapper(native)
local viewport = assert(mapper.store_viewport(901, 2, 2))
local viewport_ext = {}
for _, room in ipairs(viewport.rooms) do viewport_ext[room.ext_id] = true end
check("viewport includes connected room", viewport_ext["902"] == true)
check("viewport excludes disconnected room", viewport_ext["903"] == nil)
check("viewport uses one neighbourhood query",
  native._calls.neighbourhood == 1 and native._calls.rooms_in_box == 0,
  native._calls.neighbourhood .. "/" .. native._calls.rooms_in_box)
local query_room = assert(native.neighbourhood(center, 1).rooms[1])
local exact_query_fields = {
  id = true, ext_id = true, name = true, area = true, x = true, y = true,
  z = true, terrain = true, flags = true, exits = true, distance = true,
}
local unexpected
for key in pairs(query_room) do
  if not exact_query_fields[key] then unexpected = key; break end
end
local query_exit = assert(query_room.exits[1])
local exact_exit_fields = {
  dir = true, to = true, to_ext_id = true, command = true,
  weight = true, locked = true, door = true,
}
local unexpected_exit
for key in pairs(query_exit) do
  if not exact_exit_fields[key] then unexpected_exit = key; break end
end
check("fake neighbourhood matches native query-room fields exactly",
  unexpected == nil and query_room.id ~= nil and query_room.name ~= nil
    and query_room.flags ~= nil and query_room.exits ~= nil
    and query_room.distance ~= nil and query_room.last_seen == nil
    and query_room.user_data == nil,
  unexpected)
check("fake neighbourhood matches native query-exit fields exactly",
  unexpected_exit == nil and query_exit.dir == "e" and query_exit.to == east
    and query_exit.weight ~= nil and query_exit.locked ~= nil
    and query_exit.door ~= nil and query_exit.id == nil
    and query_exit.from == nil and query_exit.user_data == nil,
  unexpected_exit)

-- Rooms without an area still share an area value (nil) and belong in the
-- connected viewport overlay.
native = fake_map.new()
local area_less_center = assert(native.add_room({ ext_id = "911", name = "Nowhere",
  x = 0, y = 0, z = 0 }))
local area_less_east = assert(native.add_room({ ext_id = "912", name = "Elsewhere",
  x = 1, y = 0, z = 0 }))
assert(native.add_exit(area_less_center, "e", { to = area_less_east }))
mapper = load_mapper(native)
local area_less_viewport = mapper.store_viewport(911, 2, 2)
local area_less_found = {}
for _, room in ipairs(area_less_viewport and area_less_viewport.rooms or {}) do
  area_less_found[room.ext_id] = true
end
check("viewport includes connected rooms without an area",
  area_less_viewport ~= nil and area_less_found["911"] and area_less_found["912"],
  area_less_viewport)

-- Viewport reads are best-effort rendering data. Retain the error for /map
-- stats, but do not print every time the pane redraws.
native.neighbourhood = function() return nil, "viewport read denied" end
local read_output = {}
local read_real_print = print
print = function(...)
  local parts = {}
  for i = 1, select("#", ...) do parts[#parts + 1] = tostring(select(i, ...)) end
  read_output[#read_output + 1] = table.concat(parts, " ")
end
local failed_viewport = mapper.store_viewport(911, 2, 2)
mapper.on_unload()
print = read_real_print
check("viewport read failure returns no overlay", failed_viewport == nil, failed_viewport)
check("viewport read failure is retained for stats",
  mapper.stats().store_error == "viewport read denied", mapper.stats().store_error)
check("viewport read failure does not print", #read_output == 1, table.concat(read_output, " | "))
check("native unload does not claim a save", read_output[1] == "[mapper] Unloaded",
  read_output[1])

-- find({limit=500}) cannot hydrate every area-less room. Entering one omitted
-- from the initial working set must recover it by external ID before updating.
native = fake_map.new()
for i = 1, 501 do
  assert(native.add_room({ ext_id = tostring(10000 + i), name = "Area-less " .. i,
    x = i, y = -i, z = 0, user_data = { mapper = { layer = "default" } } }))
end
local hidden_id = assert(native.add_room({ ext_id = "99999", name = "Hidden high ID",
  x = 77, y = -88, z = 0, user_data = { mapper = { layer = "default" } } }))
mapper = load_mapper(native)
local original_room_by_ext = native.room_by_ext
local fail_lookup_once = true
native.room_by_ext = function(ext_id)
  if ext_id == "99999" and fail_lookup_once then
    fail_lookup_once = false
    return nil, "lookup temporarily failed"
  end
  return original_room_by_ext(ext_id)
end
enter(99999, "Hidden high ID", {}, {}, nil)
local hidden = assert(native.get_room(hidden_id))
check("lookup error does not overwrite omitted room position",
  hidden.x == 77 and hidden.y == -88, hidden.x .. "," .. hidden.y)
enter(99999, "Hidden high ID", {}, {}, nil)
hidden = assert(native.get_room(hidden_id))
check("area-less room beyond find limit keeps stored position",
  hidden.x == 77 and hidden.y == -88, hidden.x .. "," .. hidden.y)
native.room_by_ext = original_room_by_ext
mapper.clear()
check("clear removes more than 500 mapper-owned area-less rooms",
  native.stats().rooms == 0, native.stats().rooms)
-- A live synchronized Room.Info is intentionally re-recorded on plugin load;
-- clear this test fixture so the assertion measures store resurrection only.
ri.id, ri.name, ri.area, ri.exits, ri.destinations = nil, nil, nil, {}, {}
mapper = load_mapper(native)
check("cleared area-less rooms do not return on reload",
  mapper.get_room(99999) == nil and native.stats().rooms == 0,
  native.stats().rooms)

-- A capped find page may contain only unrelated shared-store rooms. Legacy
-- ownership therefore has to be indexed from the import source, not inferred
-- solely from whichever 500 native rows happen to be enumerable.
legacy_store = { rooms = {
  ["88001"] = { id = 88001, name = "Hidden imported room", x = 9, y = 10,
    layer = "default", exits = {}, connections = {} },
} }
native = fake_map.new({ legacy = legacy_store })
for i = 1, 500 do
  assert(native.add_room({ ext_id = "foreign-" .. i, name = "Foreign " .. i,
    x = i, y = i, z = 0 }))
end
mapper = load_mapper(native)
mapper.clear()
check("clear reaches imported room hidden behind 500 foreign rows",
  native.room_by_ext("88001") == nil and native.stats().rooms == 500,
  native.stats().rooms)
legacy_store = nil

-- Persisted ownership must not trust a stale numeric database row id: a shared
-- store may later contain an unrelated room at that id.
native = fake_map.new()
local foreign_id = assert(native.add_room({ ext_id = "foreign", name = "Foreign" }))
native.meta_set("plugin.mapper.owned_room_ids", tostring(foreign_id))
native.meta_set("plugin.mapper.legacy_imported", "1")
mapper = load_mapper(native)
mapper.clear()
check("stale ownership index cannot delete unrelated shared room",
  native.room_by_ext("foreign") == foreign_id and native.stats().rooms == 1,
  native.stats().rooms)

-- Store write errors are visible once per failure streak, retained for stats,
-- and re-armed by a successful write. User-invoked waypoint writes also fail
-- visibly and leave the in-memory waypoint state unchanged.
native = fake_map.new()
mapper = load_mapper(native)
local output = {}
local real_print = print
print = function(...)
  local parts = {}
  for i = 1, select("#", ...) do parts[#parts + 1] = tostring(select(i, ...)) end
  output[#output + 1] = table.concat(parts, " ")
end
local original_upsert = native.upsert_room
native.upsert_room = function() return nil, "disk full" end
enter(1201, "Write failure", {}, {}, "Errors")
enter(1201, "Write failure", {}, {}, "Errors")
local function count_line(expected)
  local count = 0
  for _, line in ipairs(output) do if line == expected then count = count + 1 end end
  return count
end
check("room write failure prints once per streak",
  count_line("[mapper] map store write failed: disk full") == 1,
  count_line("[mapper] map store write failed: disk full"))
check("last store error is exposed in stats", mapper.stats().store_error == "disk full",
  mapper.stats().store_error)
native.upsert_room = original_upsert
enter(1201, "Write success", {}, {}, "Errors")
native.upsert_room = function() return nil, "disk full" end
enter(1201, "Write failure again", {}, {}, "Errors")
check("successful write rearms store error reporting",
  count_line("[mapper] map store write failed: disk full") == 2,
  count_line("[mapper] map store write failed: disk full"))

native.upsert_room = original_upsert
enter(1201, "Write success", {}, {}, "Errors")
local original_set_waypoint = native.set_waypoint
native.set_waypoint = function() return nil, "waypoint denied" end
check("failed waypoint set returns false", mapper.set_waypoint("broken") == false)
check("failed waypoint set reports error",
  count_line("[mapper] map store write failed: waypoint denied") == 1,
  count_line("[mapper] map store write failed: waypoint denied"))
check("failed waypoint set does not change memory", mapper.get_waypoint("broken") == nil)
native.set_waypoint = original_set_waypoint
check("waypoint set recovers", mapper.set_waypoint("kept") == true)
local original_delete_waypoint = native.delete_waypoint
native.delete_waypoint = function() return nil, "delete denied" end
check("failed waypoint removal returns false", mapper.remove_waypoint("kept") == false)
check("failed waypoint removal reports error",
  count_line("[mapper] map store write failed: delete denied") == 1,
  count_line("[mapper] map store write failed: delete denied"))
check("failed waypoint removal keeps memory", mapper.get_waypoint("kept") ~= nil)
native.delete_waypoint = original_delete_waypoint
check("waypoint removal recovers", mapper.remove_waypoint("kept") == true)

native.upsert_room = function() return nil, "virtual denied" end
check("failed virtual mark returns false", mapper.mark_virtual(1201) == false)
check("failed virtual mark reports error",
  count_line("[mapper] map store write failed: virtual denied") == 1,
  count_line("[mapper] map store write failed: virtual denied"))
check("failed virtual mark rolls memory back",
  mapper.get_room(1201) and mapper.get_room(1201).virtual == false)
native.upsert_room = original_upsert
enter(1201, "Write success", {}, {}, "Errors")
local original_delete_room = native.delete_room
native.delete_room = function() return nil, "clear denied" end
check("failed clear returns false", mapper.clear() == false)
check("failed clear reports error",
  count_line("[mapper] map store write failed: clear denied") == 1,
  count_line("[mapper] map store write failed: clear denied"))
check("failed clear keeps mapper state", mapper.get_room(1201) ~= nil)
native.delete_room = original_delete_room
print = real_print

if failures > 0 then
  print(failures .. " FAILURE(S)")
  os.exit(1)
end
print("ALL PASS")
