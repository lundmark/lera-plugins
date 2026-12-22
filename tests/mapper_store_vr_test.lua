-- Mapper ownership, async-store, and shared-id VR regression tests.
package.path = "tests/?.lua;tests/?/init.lua;3scapes/?.lua;generic/?.lua;" .. package.path
local plugin_require = dofile("tests/support/plugin_require.lua")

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
local legacy_save_error
store = {
  load = function() end,
  get = function() return legacy_store end,
  set = function(value) legacy_store = value end,
  save = function()
    if legacy_save_error then error(legacy_save_error) end
  end,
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
local character_name
local autologin = { username = function() return character_name end }
plugin = { get = function(name)
  if name == "roominfo" then return roominfo end
  if name == "autologin" then return autologin end
  return nil
end }
ui = { box = function() end, rect = function(x, y, w, h)
  return { x = x, y = y, w = w, h = h }
end, text = function() end }

local command_spec
local command_stub = {
  register = function(spec) command_spec = spec; return 1 end,
  unregister = function() return true end,
}
local real_require = require
require = plugin_require.test_env(nil, { command = command_stub })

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

local function walk(id, name, exits, destinations, area, raw)
  local old = ri.name
  ri.id, ri.name, ri.exits = id, name, exits or {}
  ri.destinations, ri.area, ri.raw = destinations or {}, area, raw
  if change_callback then change_callback(name, old) end
  if info_callback then info_callback(roominfo.info()) end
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
mapper = load_mapper(native)
enter(50, "Owned", {"n"}, {n = 51}, nil)
assert(native.add_exit(owned, "portal", { to_ext = "999" }))
local live_reads = native._calls.get_room
enter(50, "Owned", {"n"}, {n = 51}, nil)
after = native.get_room(owned)
check("owned room live-reads once on every visit", native._calls.get_room == live_reads + 2,
  native._calls.get_room - live_reads)
check("owned room removes an exit inserted after hydrate",
  after.exits.n ~= nil and after.exits.portal == nil)

-- Ownership is re-checked from that live row, not trusted from hydration caches.
assert(native.update_room(owned, { user_data = { owner = "another-writer" } }))
before = native.get_room(owned)
enter(50, "MUD renamed it", {"s"}, {s = 52}, "Changed")
after = native.get_room(owned)
check("live ownership loss makes a cached room foreign", after.name == before.name
  and after.area == before.area and after.exits.n ~= nil and after.exits.s == nil
  and not mapper.is_unmappable({ id = 50, name = "MUD renamed it", exits = {"s"} }))
check("live ownership loss updates persisted ownership index",
  not (native.meta_get("plugin.mapper.owned_room_ext_ids") or ""):find("50", 1, true),
  native.meta_get("plugin.mapper.owned_room_ext_ids"))

-- A cached row ID may be reused after another writer deletes the mapper row.
-- The live check must validate external identity before ownership or exit diff.
native = fake_map.new({ reuse_room_ids = true })
mapper = load_mapper(native)
enter(489, "Waypoint reuse room", {}, {}, "Reuse")
local old_489 = assert(native.room_by_ext("489"))
assert(native.delete_room(old_489))
local waypoint_foreign = assert(native.add_room({ ext_id = "waypoint-foreign",
  name = "Waypoint foreign", x = 7, y = 8, z = 0, area = "Foreign",
  user_data = { owner = "foreign" } }))
check("waypoint setup reuses the cached row id", waypoint_foreign == old_489)
check("waypoint write recovers before a Room.Info revisit",
  mapper.set_waypoint("reuse-guard", 489) == true)
local waypoint_489 = native.room_by_ext("489")
check("waypoint never binds to a reused foreign row",
  waypoint_489 ~= nil and waypoint_489 ~= waypoint_foreign
  and native.get_waypoint("reuse-guard") == waypoint_489
  and native.get_room(waypoint_foreign).ext_id == "waypoint-foreign")

native = fake_map.new({ reuse_room_ids = true })
mapper = load_mapper(native)
enter(490, "Reused mapper room", {"n"}, {n = 491}, "Reuse")
local old_490 = assert(native.room_by_ext("490"))
assert(native.delete_room(old_490))
local foreign_reuse = assert(native.add_room({ ext_id = "foreign-y", name = "Foreign Y",
  x = 30, y = 40, z = 0, area = "Foreign",
  user_data = { owner = "foreign" } }))
check("fake map reuses freed top row id", foreign_reuse == old_490,
  tostring(foreign_reuse) .. "/" .. tostring(old_490))
check("viewport rejects a reused row before a Room.Info revisit",
  mapper.store_viewport(490, 2, 2) == nil)
enter(490, "Recreated mapper room", {"e"}, {e = 492}, "Reuse")
local recreated_490 = native.room_by_ext("490")
check("revisit recreates mapper room after foreign row reuse",
  recreated_490 ~= nil and recreated_490 ~= foreign_reuse)
check("foreign reused row is untouched", native.get_room(foreign_reuse).ext_id == "foreign-y"
  and native.get_room(foreign_reuse).name == "Foreign Y")

native = fake_map.new({ reuse_room_ids = true })
mapper = load_mapper(native)
enter(491, "Original owned", {"n", "e"}, {n = 492, e = 493}, "Reuse")
local old_491 = assert(native.room_by_ext("491"))
assert(native.delete_room(old_491))
local other_owned = assert(native.add_room({ ext_id = "other-owned", name = "Other owned",
  user_data = { mapper = { layer = "default" } } }))
assert(native.add_exit(other_owned, "n", { to_ext = "492" }))
check("fake map reuses row id for different owned room", other_owned == old_491)
enter(491, "Recreated owned", {"n", "e"}, {n = 492, e = 493}, "Reuse")
local recreated_owned = assert(native.get_room(assert(native.room_by_ext("491"))))
check("recreated owned room gets complete exits after row reuse",
  recreated_owned.exits.n and recreated_owned.exits.n.to_ext_id == "492"
  and recreated_owned.exits.e and recreated_owned.exits.e.to_ext_id == "493")
check("different owned reused row is untouched",
  native.get_room(other_owned).ext_id == "other-owned"
  and native.get_room(other_owned).exits.n.to_ext_id == "492"
  and native.get_room(other_owned).exits.e == nil)

-- The cached row can also disappear while the same external ID is recreated at
-- a different row ID. A nil cached read must re-resolve before any upsert.
native = fake_map.new({ reuse_room_ids = true })
mapper = load_mapper(native)
enter(488, "Original 488", {"n"}, {n = 489}, "Reuse")
local old_488 = assert(native.room_by_ext("488"))
assert(native.add_room({ ext_id = "row-id-anchor", name = "Anchor" }))
assert(native.delete_room(old_488))
local foreign_488 = assert(native.add_room({ ext_id = "488", name = "Foreign 488",
  x = 20, y = 21, z = 0, area = "Foreign",
  user_data = { owner = "foreign" } }))
check("same external id is recreated at a different row id", foreign_488 ~= old_488)
enter(488, "Mapper revisit 488", {"e"}, {e = 490}, "Reuse")
local preserved_488 = native.get_room(foreign_488)
check("nil cached row re-resolves and preserves same-ext foreign room",
  preserved_488.name == "Foreign 488" and preserved_488.area == "Foreign"
  and preserved_488.user_data.owner == "foreign"
  and preserved_488.exits.n == nil and preserved_488.exits.e == nil)

-- Normal Room.Info writes observe live user_data rather than replacing it with
-- the mapper's stale hydrated snapshot.
native = fake_map.new()
native.meta_set("plugin.mapper.legacy_imported", "1")
owned = assert(native.add_room({ ext_id = "60", name = "Layered", x = 1, y = 2, z = 0,
  user_data = { mapper = { layer = "default", keep = "yes" }, other = { token = 7 } } }))
mapper = load_mapper(native)
assert(native.update_room(owned, {
  user_data = { mapper = { layer = "external", keep = "yes" },
    other = { token = 8 }, live = "preserved" },
}))
enter(60, "Layered", {}, {}, nil)
after = native.get_room(owned)
check("owned Room.Info preserves live mapper user_data",
  after.user_data.mapper.layer == "external" and after.z == 0,
  after.user_data.mapper.layer .. "/" .. tostring(after.z))
check("owned Room.Info preserves unrelated live user_data",
  after.user_data.other.token == 8 and after.user_data.live == "preserved")
mapper.on_unload()
mapper = load_mapper(native)
check("reload derives the preserved live layer", mapper.get_room(60).layer == "external",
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

-- Identical snapshots still live-read the one owned row, but skip every write
-- and must never flush per room.
native = fake_map.new()
mapper = load_mapper(native)
enter(70, "Stable", {"n"}, {n = 71}, "Calls")
local calls = {}
for k, v in pairs(native._calls) do calls[k] = v end
enter(70, "Stable", {"n"}, {n = 71}, "Calls")
check("unchanged room skips upsert", native._calls.upsert_room == calls.upsert_room)
check("unchanged room skips position write", native._calls.set_position == calls.set_position)
check("unchanged snapshot performs one live row read",
  native._calls.get_room == calls.get_room + 1, native._calls.get_room - calls.get_room)
check("unchanged exits skip writes", native._calls.add_exit == calls.add_exit
  and native._calls.remove_exit == calls.remove_exit)
check("room writes never flush", native._calls.flush == 0, native._calls.flush)
check("async error is polled once per snapshot",
  native._calls.last_error == calls.last_error + 1, native._calls.last_error)

-- Two consecutive changed move observations with all listed exits resolving to
-- self learn a shared-ID VR room. Learning suppresses only: stored data stays.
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
walk(80, "VR two", {"s"}, {s = 80}, "VR")
check("one changed self-destination move is not enough to learn",
  mapper.is_unmappable({ id = 80, name = "anything", exits = {} }) == false)
walk(80, "VR three", {"e"}, {e = 80}, "VR")
check("two consecutive changed self-destination moves are learned", mapper.is_unmappable({ id = 80,
  name = "anything", exits = {} }) == true)
check("learned shared-id owned room is preserved", native.room_by_ext("80") == shared)
check("owned inbound exit to learned id is preserved", native.get_room(owned_from).exits.w ~= nil)
check("foreign inbound exit is untouched", native.get_room(foreign_from).exits.e ~= nil)
check("learned VR clears positioning anchor", mapper.current_room() == nil)
check("learned ids persist in character map metadata",
  (native.meta_get("plugin.mapper.shared_id_rooms.unknown-character") or "")
    :find("80", 1, true) ~= nil)

mapper.on_unload()
mapper = load_mapper(native)
check("learned shared id survives reload", mapper.is_unmappable({ id = 80,
  name = "VR three", exits = {} }) == true)

-- Revisiting an owned neighbour must keep a learned destination in persistence
-- even though the working graph suppresses it. Forget then restores the edge
-- without requiring another visit to the neighbour.
enter(81, "Owned from", {"w"}, {w = 80}, "VR")
local learned_edge = native.get_room(owned_from).exits.w
check("revisit preserves learned destination in native store", learned_edge ~= nil
  and (learned_edge.to == shared or learned_edge.to_ext_id == "80"),
  learned_edge and learned_edge.to_ext_id)
check("forget after revisit restores native working edge", mapper.forget_shared_id(80)
  and mapper.get_room(81) and mapper.get_room(81).connections.w == 80)

-- Relearn for the command, rollback and purge cases below.
enter(80, "VR one again", {"n"}, {n = 80}, "VR")
walk(80, "VR two again", {"s"}, {s = 80}, "VR")
walk(80, "VR three again", {"e"}, {e = 80}, "VR")
assert(native.add_exit(owned_from, "w", {to_ext = "80"}))
enter(81, "Owned from", {"w"}, {w = 80}, "VR")
learned_edge = native.get_room(owned_from).exits.w
check("reinserted learned destination survives another visit", learned_edge ~= nil
  and (learned_edge.to == shared or learned_edge.to_ext_id == "80"),
  learned_edge and learned_edge.to_ext_id)

-- Ordinary same-ID refreshes and non-Euclidean layouts are not shared-ID
-- evidence, even when a name or exit set changes.
enter(90, "Ordinary", {"n"}, {n = 91}, "VR")
enter(90, "Ordinary", {"n"}, {n = 91}, "VR")
check("same snapshot is not learned", mapper.is_unmappable({ id = 90,
  name = "Ordinary", exits = {"n"} }) == false)
enter(91, "Unique VR", {"s"}, {s = 90}, "VR")
check("unique-id VR room maps normally", native.room_by_ext("91") ~= nil)

enter(500, "Hall", {"n"}, {n = 501}, "Ordinary")
enter(501, "Vault", {"s"}, {s = 500}, "Ordinary")
enter(501, "Vault", {"s", "e"}, {s = 500, e = 502}, "Ordinary")
check("same-id added exit is not learned or deleted",
  not mapper.is_unmappable({ id = 501, name = "Vault", exits = {"s", "e"} })
  and native.room_by_ext("500") ~= nil and native.room_by_ext("501") ~= nil)

enter(600, "Lit room", {"n"}, {n = 600}, "Ordinary")
walk(600, "Darkness", {"n"}, {n = 600}, "Ordinary")
check("in-place rename is not learned or deleted",
  not mapper.is_unmappable({ id = 600, name = "Darkness", exits = {"n"} })
  and native.room_by_ext("600") ~= nil)

enter(460, "Maze", {"n", "e"}, {n = 460, e = 0}, "Ordinary")
walk(460, "Dark maze", {"n", "e"}, {n = 460, e = 0}, "Ordinary")
check("self loop plus unresolved exit and in-place rename never learns",
  not mapper.is_unmappable({ id = 460, name = "Dark maze", exits = {"n", "e"} })
  and native.room_by_ext("460") ~= nil)

enter(610, "Mixed first", {"n"}, {n = 610}, "Ordinary")
walk(610, "Mixed second", {"n", "e"}, {n = 610, e = 611}, "Ordinary")
check("self destination plus a different room is not learned",
  not mapper.is_unmappable({ id = 610, name = "Mixed second", exits = {"n", "e"} })
  and native.room_by_ext("610") ~= nil)

enter(200, "Repeated first", {"e"}, {e = 201}, "VR")
walk(201, "Bridge", {"w", "e"}, {w = 200, e = 200}, "VR")
walk(200, "Repeated elsewhere", {"w"}, {w = 201}, "VR")
check("non-Euclidean changed re-entry is not learned or deleted",
  not mapper.is_unmappable({ id = 200, name = "again", exits = {} })
  and native.room_by_ext("200") ~= nil)

enter(700, "Reconnect room", {"n"}, {n = 700}, "VR")
enter(700, "Reconnect room", {"n"}, {n = 700}, "VR")
check("reconnect resend of current room is not learned or deleted",
  not mapper.is_unmappable({ id = 700, name = "Reconnect room", exits = {"n"} })
  and native.room_by_ext("700") ~= nil)

enter(705, "Neutral one", {"n"}, {n = 705}, "VR")
walk(705, "Neutral two", {"s"}, {s = 705}, "VR")
enter(705, "Neutral two", {"s"}, {s = 705}, "VR")
walk(705, "Neutral three", {"e"}, {e = 705}, "VR")
check("identical same-room refresh is neutral to learning counter",
  mapper.is_unmappable({ id = 705, name = "anything", exits = {} }))

-- A failed cleanup batch must roll back both native state and mapper state.
local rollback_target = assert(native.add_room({ ext_id = "120", name = "Rollback VR",
  user_data = { mapper = { layer = "default" } } }))
local rollback_source = assert(native.add_room({ ext_id = "121", name = "Rollback source",
  user_data = { mapper = { layer = "default" } } }))
assert(native.add_exit(rollback_source, "e", { to = rollback_target }))
enter(120, "Rollback one", {"n"}, {n = 120}, "VR")
walk(120, "Rollback two", {"s"}, {s = 120}, "VR")
local original_meta_set = native.meta_set
native.meta_set = function(key, value)
  if key == "plugin.mapper.shared_id_rooms.unknown-character" then
    return nil, "metadata denied"
  end
  return original_meta_set(key, value)
end
walk(120, "Rollback three", {"e"}, {e = 120}, "VR")
check("failed learning restores the learned set and working room",
  not mapper.is_unmappable({ id = 120, name = "Rollback", exits = {} })
  and mapper.get_room(120) ~= nil)
check("failed learning rolls back room and inbound exit",
  native.room_by_ext("120") == rollback_target
  and native.get_room(rollback_source).exits.e ~= nil)
native.meta_set = original_meta_set
local adds_before_retry = native._calls.add_exit
enter(121, "Rollback source", {"e"}, {e = 120}, "VR")
check("failed cleanup does not drift the exit cache",
  native._calls.add_exit == adds_before_retry, native._calls.add_exit - adds_before_retry)

-- The authoritative flag is exactly integer 1 (and boolean true for defensive
-- compatibility). Lua's truthy numeric zero must never trigger cleanup.
check("no_explorer integer zero is not unmappable",
  not mapper.is_unmappable({ id = 89, raw = { no_explorer = 0 } }))
check("no_explorer integer zero with num zero is not unmappable",
  not mapper.is_unmappable({ id = 0, raw = { num = 0, no_explorer = 0 } }))
check("no_explorer integer one is unmappable",
  mapper.is_unmappable({ id = 89, raw = { no_explorer = 1 } }))
check("no_explorer boolean true is unmappable",
  mapper.is_unmappable({ id = 89, raw = { no_explorer = true } }))
check("no_explorer strings are not unmappable",
  not mapper.is_unmappable({ id = 89, raw = { no_explorer = "1" } })
  and not mapper.is_unmappable({ id = 89, raw = { no_explorer = "true" } }))
check("no_explorer false and other numbers are not unmappable",
  not mapper.is_unmappable({ id = 89, raw = { no_explorer = false } })
  and not mapper.is_unmappable({ id = 89, raw = { no_explorer = 2 } }))
check("missing no_explorer leaves client fallback available",
  mapper.is_unmappable({ id = 80, raw = {} }))

local zero_flagged_owned = assert(native.add_room({ ext_id = "89", name = "Zero flag",
  user_data = { mapper = { layer = "default" } } }))
enter(89, "Zero flag", {}, {}, "VR", { no_explorer = 0 })
check("no_explorer zero does not clean owned data",
  native.room_by_ext("89") == zero_flagged_owned)

enter(88, "Zero fallback one", {"n"}, {n = 88}, "VR", { no_explorer = 0 })
walk(88, "Zero fallback two", {"s"}, {s = 88}, "VR", { no_explorer = 0 })
walk(88, "Zero fallback three", {"e"}, {e = 88}, "VR", { no_explorer = 0 })
check("explicit no_explorer zero disables client fallback learning",
  not mapper.is_unmappable({ id = 88, raw = {} }) and mapper.get_room(88) ~= nil)

enter(87, "Anchor before id-less VR", {}, {}, "VR", { no_explorer = 0 })
enter(0, "ID-less authoritative VR", {}, {}, "VR", { num = 0, no_explorer = 1 })
check("id-less authoritative frame clears positioning anchor",
  mapper.current_room() == nil)

enter(86, "Authoritative rollback", {}, {}, "VR", { no_explorer = 0 })
local authoritative_rollback = assert(native.room_by_ext("86"))
local original_delete_room = native.delete_room
native.delete_room = function(room_id)
  if room_id == authoritative_rollback then
    return nil, "authoritative cleanup denied"
  end
  return original_delete_room(room_id)
end
enter(86, "Authoritative rollback", {}, {}, "VR", { no_explorer = 1 })
check("failed authoritative cleanup suppresses working room but preserves store",
  mapper.get_room(86) == nil and mapper.current_room() == nil
  and native.room_by_ext("86") == authoritative_rollback,
  string.format("working=%s current=%s stored=%s expected=%s",
    tostring(mapper.get_room(86) ~= nil), tostring(mapper.current_room() ~= nil),
    tostring(native.room_by_ext("86")), tostring(authoritative_rollback)))
native.delete_room = original_delete_room

local flagged_owned = assert(native.add_room({ ext_id = "92", name = "Flagged VR",
  user_data = { mapper = { layer = "default" } } }))
enter(92, "Flagged VR", {}, {}, "VR", { no_explorer = 1 })
check("GMCP integer no_explorer is unmappable", mapper.get_room(92) == nil
  and native.room_by_ext("92") == nil and native.get_room(flagged_owned) == nil)
check("GMCP no_explorer is not persisted as learned",
  not mapper.is_unmappable({ id = 92, name = "ordinary later", exits = {} })
  and not (native.meta_get("plugin.mapper.shared_id_rooms.unknown-character") or "")
    :find("92", 1, true))

local version_before_empty_cleanup = mapper.store_version()
enter(999, "Never stored", {}, {}, "VR", { no_explorer = true })
check("no_explorer without a cleanup target does not bump store version",
  mapper.store_version() == version_before_empty_cleanup,
  mapper.store_version() - version_before_empty_cleanup)

enter(93, "Learned then flagged one", {"n"}, {n = 93}, "VR")
walk(93, "Learned then flagged two", {"s"}, {s = 93}, "VR")
walk(93, "Learned then flagged three", {"e"}, {e = 93}, "VR")
local learned_then_flagged = assert(native.room_by_ext("93"))
original_meta_set = native.meta_set
native.meta_set = function(key, value)
  if key == "plugin.mapper.shared_id_rooms.unknown-character" then
    return nil, "authoritative metadata denied"
  end
  return original_meta_set(key, value)
end
enter(93, "Authoritative now", {}, {}, "VR", { no_explorer = true })
check("failed learned-to-authoritative conversion rolls back graph and mark",
  native.room_by_ext("93") == learned_then_flagged
  and mapper.is_unmappable({ id = 93, raw = {} }))
native.meta_set = original_meta_set
enter(93, "Authoritative retry", {}, {}, "VR", { no_explorer = true })
check("no_explorer cleans an already learned owned id",
  native.room_by_ext("93") == nil and native.get_room(learned_then_flagged) == nil)
check("no_explorer removes an earlier learned mark",
  not mapper.is_unmappable({ id = 93, raw = {} })
  and not (native.meta_get("plugin.mapper.shared_id_rooms.unknown-character") or "")
    :find("93", 1, true))

-- Commands expose and forget learned IDs.
local output, real_print = {}, print
print = function(...)
  local parts = {}
  for i = 1, select("#", ...) do parts[#parts + 1] = tostring(select(i, ...)) end
  output[#output + 1] = table.concat(parts, " ")
end
command_spec.handler("vr")
print = real_print
check("map vr lists learned id", table.concat(output, "\n"):find("80", 1, true) ~= nil)
check("map vr omits authoritative no_explorer id",
  table.concat(output, "\n"):find("92", 1, true) == nil)

original_meta_set = native.meta_set
native.meta_set = function(key, value)
  if key == "plugin.mapper.shared_id_rooms.unknown-character" then
    return nil, "forget denied"
  end
  return original_meta_set(key, value)
end
check("failed forget restores the learned set", mapper.forget_shared_id(80) == false
  and mapper.is_unmappable({ id = 80, name = "still learned", exits = {} }))
native.meta_set = original_meta_set
command_spec.handler("vr forget 80")
check("map vr forget unlearns id", mapper.is_unmappable({ id = 80,
  name = "VR again", exits = {} }) == false)
check("map vr forget restores preserved room to working set", mapper.get_room(80) ~= nil)

-- Explicit purge is destructive only with the confirmation token, and does
-- not unlearn the ID.
enter(80, "VR one", {"n"}, {n = 80}, "VR")
walk(80, "VR two", {"s"}, {s = 80}, "VR")
walk(80, "VR three", {"e"}, {e = 80}, "VR")
assert(native.add_exit(owned_from, "w", { to_ext = "80" }))
command_spec.handler("vr purge 80")
check("map vr purge requires confirmation", native.room_by_ext("80") == shared)
command_spec.handler("vr purge 80 confirm")
check("confirmed purge deletes owned learned row", native.room_by_ext("80") == nil)
check("confirmed purge removes owned inbound exit", native.get_room(owned_from).exits.w == nil)
check("confirmed purge leaves foreign inbound exit record",
  native.get_room(foreign_from).exits.e ~= nil)
check("purge keeps id learned", mapper.is_unmappable({ id = 80, name = "VR", exits = {} }))
check("forget after purge does not restore deleted data", mapper.forget_shared_id(80)
  and native.room_by_ext("80") == nil and native.get_room(owned_from).exits.w == nil
  and mapper.get_room(80) == nil)

-- Legacy mode persists the learned set in mapper.json and restores it.
legacy_store = nil
mapper = load_mapper(nil)
enter(94, "Legacy source", {"e"}, {e = 95}, "VR")
enter(95, "Legacy generated one", {"n"}, {n = 95}, "VR")
walk(95, "Legacy generated two", {"s"}, {s = 95}, "VR")
walk(95, "Legacy generated three", {"e"}, {e = 95}, "VR")
enter(94, "Legacy source", {"e"}, {e = 95}, "VR")
check("legacy shared id is saved per character", legacy_store
  and legacy_store.shared_id_rooms_by_character
  and (legacy_store.shared_id_rooms_by_character["unknown-character"] or "")
    :find("95", 1, true) ~= nil)
check("legacy suppression preserves serialized target and inbound edge",
  legacy_store.rooms and legacy_store.rooms["95"]
  and legacy_store.rooms["94"] and legacy_store.rooms["94"].connections.e == 95)
check("legacy learned room is suppressed from working set", mapper.get_room(95) == nil)
check("legacy forget restores intact target and inbound edge", mapper.forget_shared_id(95)
  and mapper.get_room(95) ~= nil and mapper.get_room(94).connections.e == 95)
enter(95, "Legacy generated one again", {"n"}, {n = 95}, "VR")
walk(95, "Legacy generated two again", {"s"}, {s = 95}, "VR")
walk(95, "Legacy generated three again", {"e"}, {e = 95}, "VR")
enter(94, "Legacy source changed", {"e"}, {e = 97}, "VR")
mapper.save()
check("legacy source can replace a suppressed destination in place",
  legacy_store.rooms["94"].connections.e == 97,
  legacy_store.rooms["94"].connections.e)
check("legacy forget keeps the replacement destination", mapper.forget_shared_id(95)
  and mapper.get_room(94).connections.e == 97)
mapper.on_unload()
mapper = load_mapper(nil)
check("legacy forgotten id stays unlearned after reload", mapper.is_unmappable({ id = 95,
  name = "Legacy generated", exits = {} }) == false)
legacy_store = nil

-- Once a server supplies no_explorer, that field alone decides the frame.
-- An explicit zero corrects a stale client-side learn and restores preserved
-- graph data before the same frame is mapped normally.
native = fake_map.new()
native.meta_set("plugin.mapper.legacy_imported", "1")
local zero_unlearn_target = assert(native.add_room({ ext_id = "140",
  name = "Learned before server upgrade", x = 0, y = 0, z = 0,
  user_data = { mapper = { layer = "default" } } }))
local zero_unlearn_source = assert(native.add_room({ ext_id = "141",
  name = "Upgrade neighbour", x = 1, y = 0, z = 0,
  user_data = { mapper = { layer = "default" } } }))
assert(native.add_exit(zero_unlearn_source, "w", { to = zero_unlearn_target }))
native.meta_set("plugin.mapper.owned_room_ext_ids", "140,141")
mapper = load_mapper(native)
enter(141, "Upgrade neighbour", {"w"}, {w = 140}, "VR")
enter(140, "Old server one", {"n"}, {n = 140}, "VR")
walk(140, "Old server two", {"s"}, {s = 140}, "VR")
walk(140, "Old server three", {"e"}, {e = 140}, "VR")
check("native setup learns id while field is missing",
  mapper.is_unmappable({ id = 140, raw = {} }))
enter(140, "Upgraded ordinary room", {"e"}, {e = 141}, "VR",
  { no_explorer = 0 })
local zero_unlearn_ids = mapper.shared_id_rooms()
local zero_unlearn_output, zero_unlearn_print = {}, print
print = function(...)
  local parts = {}
  for i = 1, select("#", ...) do parts[#parts + 1] = tostring(select(i, ...)) end
  zero_unlearn_output[#zero_unlearn_output + 1] = table.concat(parts, " ")
end
command_spec.handler("vr")
print = zero_unlearn_print
check("native explicit zero maps and unlearns on the same frame",
  mapper.get_room(140) ~= nil and mapper.current_room()
    and mapper.current_room().id == 140 and #zero_unlearn_ids == 0
    and not table.concat(zero_unlearn_output, "\n"):find("140", 1, true))
check("native explicit zero restores suppressed neighbour edge",
  mapper.get_room(141) and mapper.get_room(141).connections.w == 140)

legacy_store = nil
mapper = load_mapper(nil)
enter(151, "Legacy upgrade neighbour", {"w"}, {w = 150}, "VR")
enter(150, "Legacy old server one", {"n"}, {n = 150}, "VR")
walk(150, "Legacy old server two", {"s"}, {s = 150}, "VR")
walk(150, "Legacy old server three", {"e"}, {e = 150}, "VR")
check("legacy setup learns id while field is missing",
  mapper.is_unmappable({ id = 150, raw = {} }))
enter(150, "Legacy upgraded ordinary room", {"e"}, {e = 151}, "VR",
  { no_explorer = false })
check("legacy explicit false maps and unlearns on the same frame",
  mapper.get_room(150) ~= nil and mapper.current_room()
    and mapper.current_room().id == 150 and #mapper.shared_id_rooms() == 0)
check("legacy explicit false restores suppressed neighbour edge",
  mapper.get_room(151) and mapper.get_room(151).connections.w == 150)
legacy_store = nil

-- Authoritative deletion must not leave the target in working suppression
-- metadata, because unrelated writes serialize that metadata back to native.
native = fake_map.new()
native.meta_set("plugin.mapper.legacy_imported", "1")
local deleted_target = assert(native.add_room({ ext_id = "160",
  name = "Authoritatively deleted", x = 0, y = 0, z = 0,
  user_data = { mapper = { layer = "default" } } }))
local deleted_neighbour = assert(native.add_room({ ext_id = "161",
  name = "Deletion neighbour", x = 1, y = 0, z = 0,
  user_data = { mapper = { layer = "default" } } }))
assert(native.add_exit(deleted_neighbour, "e", { to = deleted_target }))
native.meta_set("plugin.mapper.owned_room_ext_ids", "160,161")
mapper = load_mapper(native)
enter(161, "Deletion neighbour", {"e"}, {e = 160}, "VR")
enter(160, "Authoritatively deleted", {}, {}, "VR", { no_explorer = 1 })
check("authoritative cleanup removes resolved owned inbound exit",
  native.room_by_ext("160") == nil
    and native.get_room(deleted_neighbour).exits.e == nil)
assert(native.delete_room(deleted_neighbour))
mapper.set_waypoint("after-authoritative-cleanup", 161)
deleted_neighbour = assert(native.room_by_ext("161"))
local after_waypoint_exit = native.get_room(deleted_neighbour).exits.e
check("waypoint write cannot restore authoritatively deleted destination",
  not after_waypoint_exit or (after_waypoint_exit.to == nil
    and after_waypoint_exit.to_ext_id ~= "160"))
native.remove_exit(deleted_neighbour, "e")
mapper.mark_virtual(161)
local after_virtual_exit = native.get_room(deleted_neighbour).exits.e
check("virtual mark cannot restore authoritatively deleted destination",
  not after_virtual_exit or (after_virtual_exit.to == nil
    and after_virtual_exit.to_ext_id ~= "160"))

-- incoming() cannot report an unresolved external destination. Cleanup still
-- has to remove such edges from mapper-owned rooms using the hydrated cache.
native = fake_map.new()
native.meta_set("plugin.mapper.legacy_imported", "1")
local unresolved_source = assert(native.add_room({ ext_id = "170",
  name = "Unresolved source", x = 0, y = 0, z = 0,
  user_data = { mapper = { layer = "default" } } }))
assert(native.add_exit(unresolved_source, "portal", { to_ext = "171" }))
native.meta_set("plugin.mapper.owned_room_ext_ids", "170")
mapper = load_mapper(native)
local unresolved_before = native.get_room(unresolved_source).exits.portal
check("unresolved cleanup setup has only to_ext_id",
  unresolved_before and unresolved_before.to == nil
    and unresolved_before.to_ext_id == "171")
enter(171, "Authoritative unresolved target", {}, {}, "VR",
  { no_explorer = 1 })
check("authoritative cleanup removes cached unresolved owned exit",
  native.get_room(unresolved_source).exits.portal == nil)

-- Failed legacy persistence restores the filtered working state.
mapper = load_mapper(nil)
enter(96, "Legacy rollback one", {"n"}, {n = 96}, "VR")
walk(96, "Legacy rollback two", {"s"}, {s = 96}, "VR")
legacy_save_error = "legacy save denied"
walk(96, "Legacy rollback three", {"e"}, {e = 96}, "VR")
legacy_save_error = nil
check("legacy save failure restores learned set and working room",
  not mapper.is_unmappable({ id = 96, name = "Legacy rollback", exits = {} })
  and mapper.get_room(96) ~= nil)
legacy_store = nil

-- Existing flags above bit 31 survive virtual-bit changes.
native = fake_map.new()
native.meta_set("plugin.mapper.legacy_imported", "1")
local high_flags_room = assert(native.add_room({ ext_id = "130", name = "High flags",
  flags = 2147483649, user_data = { mapper = { layer = "default" } } }))
mapper = load_mapper(native)
check("clearing virtual preserves bit 31", mapper.unmark_virtual(130)
  and native.get_room(high_flags_room).flags == 2147483648,
  native.get_room(high_flags_room).flags)
check("setting virtual preserves bit 31", mapper.mark_virtual(130)
  and native.get_room(high_flags_room).flags == 2147483649,
  native.get_room(high_flags_room).flags)

-- Character-scoped metadata migrates once and switches without contamination.
native = fake_map.new()
native.meta_set("plugin.mapper.legacy_imported", "1")
native.meta_set("plugin.mapper.shared_id_rooms", "810")
assert(native.add_room({ ext_id = "810", name = "Alice hidden",
  user_data = { mapper = { layer = "default" } } }))
character_name = nil
mapper = load_mapper(native)
check("old native learned key waits for a known character",
  native.meta_get("plugin.mapper.shared_id_rooms") == "810"
  and native.meta_get("plugin.mapper.shared_id_rooms.unknown-character") == nil
  and mapper.get_room(810) ~= nil)
character_name = "Alice"
local migrated_alice_ids = mapper.shared_id_rooms()
check("old native learned key migrates to first non-unknown character",
  native.meta_get("plugin.mapper.shared_id_rooms") == nil
  and native.meta_get("plugin.mapper.shared_id_rooms.alice") == "810"
  and #migrated_alice_ids == 1 and migrated_alice_ids[1] == 810)
check("migrated Alice id is suppressed", mapper.get_room(810) == nil)
character_name = "Bob"
check("switching character swaps learned set", #mapper.shared_id_rooms() == 0
  and mapper.get_room(810) ~= nil)
enter(820, "Bob VR one", {"n"}, {n = 820}, "VR")
walk(820, "Bob VR two", {"s"}, {s = 820}, "VR")
walk(820, "Bob VR three", {"e"}, {e = 820}, "VR")
check("Bob learns independently", mapper.is_unmappable({ id = 820, name = "Bob", exits = {} })
  and native.meta_get("plugin.mapper.shared_id_rooms.bob") == "820")
character_name = "A B/%"
check("special character name starts with an independent set",
  #mapper.shared_id_rooms() == 0)
enter(825, "Encoded VR one", {"n"}, {n = 825}, "VR")
walk(825, "Encoded VR two", {"s"}, {s = 825}, "VR")
walk(825, "Encoded VR three", {"e"}, {e = 825}, "VR")
check("character metadata suffix is safely encoded",
  native.meta_get("plugin.mapper.shared_id_rooms.a%20b%2F%25") == "825")
character_name = "Alice"
local alice_ids = mapper.shared_id_rooms()
check("switching back restores Alice suppression only", #alice_ids == 1
  and alice_ids[1] == 810 and mapper.get_room(810) == nil and mapper.get_room(820) ~= nil)

legacy_store = {
  rooms = { ["830"] = { id = 830, name = "Legacy migrated", exits = {},
    connections = {}, layer = "default" } },
  shared_id_rooms = "830",
}
character_name = nil
mapper = load_mapper(nil)
check("old legacy learned key waits for a known character",
  legacy_store.shared_id_rooms == "830"
  and (not legacy_store.shared_id_rooms_by_character
    or legacy_store.shared_id_rooms_by_character["unknown-character"] == nil)
  and mapper.get_room(830) ~= nil)
character_name = "Carol"
local migrated_carol_ids = mapper.shared_id_rooms()
check("old legacy learned key migrates to first non-unknown character",
  legacy_store.shared_id_rooms == nil and legacy_store.shared_id_rooms_by_character
  and legacy_store.shared_id_rooms_by_character.carol == "830"
  and #migrated_carol_ids == 1 and migrated_carol_ids[1] == 830)
check("legacy migration suppresses migrated id", mapper.get_room(830) == nil)

-- Moving a legacy profile onto a native-map build preserves both scoped and
-- still-profile-wide learned metadata before the import marker is committed.
legacy_store = {
  rooms = {
    ["840"] = { id = 840, name = "Scoped legacy VR", exits = {}, connections = {},
      layer = "default" },
    ["841"] = { id = 841, name = "Profile legacy VR", exits = {}, connections = {},
      layer = "default" },
  },
  shared_id_rooms_by_character = { alice = "840" },
  shared_id_rooms = "841",
}
character_name = "Alice"
native = fake_map.new({ legacy = legacy_store })
mapper = load_mapper(native)
check("native import preserves scoped legacy learned metadata",
  native.meta_get("plugin.mapper.shared_id_rooms.alice") == "840,841"
  and mapper.get_room(840) == nil and mapper.get_room(841) == nil)
check("native import consumes profile-wide metadata for first known character",
  native.meta_get("plugin.mapper.shared_id_rooms") == nil)

character_name = nil
local hint_output, hint_real_print = {}, print
print = function(...)
  local parts = {}
  for i = 1, select("#", ...) do parts[#parts + 1] = tostring(select(i, ...)) end
  hint_output[#hint_output + 1] = table.concat(parts, " ")
end
command_spec.handler("vr")
command_spec.handler("vr")
command_spec.handler("vr help")
print = hint_real_print
local hints = 0
for _, line in ipairs(hint_output) do
  if line:find("unknown-character", 1, true) then hints = hints + 1 end
end
check("map vr prints unknown-character hint once", hints == 1, hints)
local help_text = table.concat(hint_output, "\n")
check("map vr help explains fallback and authoritative field",
  help_text:find("best-effort", 1, true)
  and help_text:find("no_explorer", 1, true)
  and help_text:find("integer 0/1", 1, true)
  and help_text:find("missing", 1, true)
  and help_text:find("suppressed without deleting", 1, true)
  and help_text:find("revisiting", 1, true)
  and help_text:find("re%-add"), help_text)
legacy_store = nil
character_name = nil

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
check("synchronous paths each report", joined:find("room denied", 1, true)
  and joined:find("waypoint denied", 1, true))
check("async writer error is not printed twice",
  not joined:find("map async writer failed", 1, true), joined)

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
