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

mapper.clear()
check("clear removes plugin-owned native rooms",
  native.room_by_ext("100") == nil and native.room_by_ext("101") == nil)
check("clear removes native waypoints", native.get_waypoint("north") == nil)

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

if failures > 0 then
  print(failures .. " FAILURE(S)")
  os.exit(1)
end
print("ALL PASS")
