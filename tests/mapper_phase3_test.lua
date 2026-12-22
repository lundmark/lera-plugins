-- Mapper v2 Phase 3 placement, editing, undo, and special-exit tests.
package.path = "tests/?.lua;tests/?/init.lua;3scapes/?.lua;generic/?.lua;" .. package.path
local plugin_require = dofile("tests/support/plugin_require.lua")
local fake_map = require("support.fake_map")

local failures = 0
local real_print = print
local function check(name, ok, detail)
  if ok then real_print("CASE " .. name .. ": PASS") else
    failures = failures + 1
    real_print("CASE " .. name .. ": FAIL" .. (detail and (" - " .. tostring(detail)) or ""))
  end
end

-- Exercise the fake against the exact Phase 3 result contracts before using
-- it as mapper's backing store.
local model = fake_map.new()
local ma = assert(model.add_room({ext_id = "a", name = "A", area = "Model",
  x = 0, y = 0, z = 0}))
local mb = assert(model.add_room({ext_id = "b", name = "B", area = "Model",
  x = 0, y = 0, z = 0}))
local mc = assert(model.add_room({ext_id = "c", name = "C", area = "Model",
  x = 4, y = 4, z = 0}))
local at, stacked = model.room_at("Model", 0, 0, 0)
check("fake room_at returns lowest id and stack count",
  at.id == ma and stacked == 2, tostring(at.id) .. "/" .. tostring(stacked))
local placed, place_err, collision = model.place(mc, 0, 0, 0)
check("fake place reports collision without moving",
  placed == nil and place_err == "position occupied" and collision.collided_with == ma
    and model.get_room(mc).x == 4)
local spiral, spiral_result = model.place(mc, 0, 0, 0, {resolve = "spiral"})
check("fake place uses Manhattan then x/y spiral order",
  spiral and spiral_result.x == -1 and spiral_result.y == 0 and spiral_result.shifted)
local custom_ok = pcall(model.link, ma, "enter portal", mb, {bidirectional = true})
check("fake link validates custom reverse before mutation",
  custom_ok == false and model.get_room(ma).exits["enter portal"] == nil)
assert(model.link(ma, "portal", mb, {command = "enter portal",
  bidirectional = true, reverse_dir = "out"}))
check("fake link clears inherited command on reverse exit",
  model.get_room(ma).exits.portal.command == "enter portal"
    and model.get_room(mb).exits.out.command == nil)
assert(model.add_exit(mb, "back", {to = ma, command = "existing return"}))
assert(model.link(ma, "forward", mb, {command = "new forward",
  bidirectional = true, reverse_dir = "back"}))
check("fake link preserves an existing reverse command when not overridden",
  model.get_room(mb).exits.back.command == "existing return")
assert(model.add_exit(mb, "out", {to = mc}))
local removed, reverse_removed = model.unlink(ma, "portal",
  {bidirectional = true, reverse_dir = "out"})
check("fake unlink preserves an asymmetric reverse exit",
  removed == true and reverse_removed == false and model.get_room(mb).exits.out.to == mc)
local model_view = assert(model.view("Model", 0, 0, 0, 3, 3))
check("fake view returns Phase 3 viewport payload",
  model_view.area == "Model" and model_view.z == 0
    and model_view.bounds.x1 == -1 and model_view.bounds.x2 == 1
    and type(model_view.rooms) == "table" and type(model_view.exits) == "table")
local model_areas = model.areas()
local model_levels = assert(model.z_levels("Model"))
check("fake areas includes exact placed count",
  model_areas[1].rooms == 3 and model_areas[1].placed == 3)
check("fake z_levels returns sorted exact bounds", #model_levels == 1
  and model_levels[1].z == 0 and model_levels[1].rooms == 3
  and model_levels[1].x1 == -1 and model_levels[1].y1 == 0
  and model_levels[1].x2 == 0 and model_levels[1].y2 == 0)
local model_stats = model.stats()
check("fake writer telemetry becomes dirty after writes",
  model_stats.pending_writes > 0 and model_stats.dirty == true
    and model_stats.commit_count == 0 and model_stats.writer_healthy == true)
assert(model.flush())
model_stats = model.stats()
check("fake flush clears telemetry and increments commits",
  model_stats.pending_writes == 0 and model_stats.dirty == false
    and model_stats.commit_count == 1)

local clock = 1000
lera = { time = function() clock = clock + 1; return clock end }
local saved
local store_save_count = 0
store = {
  load = function() end, get = function() return saved end,
  set = function(value) saved = value end,
  save = function() store_save_count = store_save_count + 1 end,
}
local timer_callbacks = {}
local timer_after_calls, timer_cancel_calls, next_timer_id = 0, 0, 0
timer = {
  after = function(delay, callback)
    next_timer_id = next_timer_id + 1
    timer_after_calls = timer_after_calls + 1
    timer_callbacks[next_timer_id] = { delay = delay, callback = callback }
    return next_timer_id
  end,
  cancel = function(id)
    timer_cancel_calls = timer_cancel_calls + 1
    timer_callbacks[id] = nil
    return true
  end,
}
local function pending_timer_count()
  local count = 0
  for _ in pairs(timer_callbacks) do count = count + 1 end
  return count
end
local function run_pending_timer()
  local id, pending
  for candidate, item in pairs(timer_callbacks) do id, pending = candidate, item end
  if not pending then return false end
  timer_callbacks[id] = nil
  pending.callback()
  return true
end
ui = {
  box = function() end,
  rect = function(x, y, w, h) return { x = x, y = y, w = w, h = h } end,
  text = function() end,
}

local ri = { id = nil, name = nil, area = nil, exits = {}, destinations = {}, raw = nil }
local change_callbacks, info_callbacks = {}, {}
local roominfo = {
  room_id = function() return ri.id end,
  room = function() return ri.name end,
  area = function() return ri.area end,
  exits = function() return ri.exits end,
  exit_destinations = function() return ri.destinations end,
  info = function()
    return { room_id = ri.id, room = ri.name, area = ri.area,
      exits = ri.exits, raw = ri.raw }
  end,
  is_synced = function() return ri.id ~= nil end,
  on_room_change = function(fn) change_callbacks[#change_callbacks + 1] = fn; return #change_callbacks end,
  off_room_change = function() return true end,
  on_room_info = function(fn) info_callbacks[#info_callbacks + 1] = fn; return #info_callbacks end,
  off_room_info = function() return true end,
}

local handed = {}
local speedwalk = {
  run_commands = function(commands)
    local result = {}
    for i, value in ipairs(commands) do result[i] = value end
    handed[#handed + 1] = result
    return true
  end,
}
local character_name = "Alice"
local autologin = { username = function() return character_name end }
local modules = { roominfo = roominfo, speedwalk = speedwalk, autologin = autologin }
plugin = { get = function(name) return modules[name] end }

local command_spec
local command_stub = {
  register = function(spec) command_spec = spec; return 1 end,
  unregister = function() return true end,
}
require = plugin_require.test_env(nil, { command = command_stub })

local output = {}
print = function(...)
  local parts = {}
  for i = 1, select("#", ...) do parts[#parts + 1] = tostring(select(i, ...)) end
  output[#output + 1] = table.concat(parts, " ")
end
local function command(text)
  output = {}
  command_spec.handler(text)
  return table.concat(output, "\n")
end
local function output_has(needle)
  return table.concat(output, "\n"):find(needle, 1, true) ~= nil
end

local native = fake_map.new()
_G.map = native
package.loaded.mapper = nil
local mapper = require("mapper")
mapper.on_load()

local function enter(id, name, exits, destinations, area)
  local old_id, old_name = ri.id, ri.name
  ri.id, ri.name, ri.exits = id, name, exits or {}
  ri.destinations, ri.area, ri.raw = destinations or {}, area, {}
  if old_id ~= id or old_name ~= name then
    for _, callback in ipairs(change_callbacks) do callback(name, old_name) end
  end
  for _, callback in ipairs(info_callbacks) do callback(roominfo.info()) end
end

enter(1, "Start", {"n"}, {n = 2}, "Town")
enter(2, "North", {"s", "e"}, {s = 1, e = 3}, "Town")
enter(3, "East", {"w"}, {w = 2}, "Town")
enter(2, "North", {"s", "e"}, {s = 1, e = 3}, "Town")
enter(4, "Collision", {"n"}, {n = 2}, "Town")
local collision_room = mapper.get_room(4)
check("discovery resolves collisions with native spiral placement",
  collision_room.x == -1 and collision_room.y == 0 and native._calls.place > 0,
  collision_room.x .. "," .. collision_room.y)

local real_place = native.place
local set_position_calls = native._calls.set_position
native.place = function(id, x, y, z, opts)
  if opts and opts.resolve == "spiral" then return nil, "no free position in radius" end
  return real_place(id, x, y, z, opts)
end
enter(5, "Exhausted", {"s"}, {s = 4}, "Town")
check("discovery falls back to forced position when spiral is exhausted",
  mapper.get_room(5) ~= nil and native.room_by_ext("5") ~= nil
    and native._calls.set_position == set_position_calls + 1)
native.place = real_place

-- Older Phase 2 builds have no place(), so discovery still persists through
-- set_position without crashing.
mapper.on_unload()
native = fake_map.new()
native.place = nil
_G.map = native
ri.id, ri.name, ri.exits, ri.destinations = nil, nil, {}, {}
change_callbacks, info_callbacks = {}, {}
package.loaded.mapper = nil
mapper = require("mapper")
mapper.on_load()
enter(10, "Old Start", {"n"}, {n = 11}, "Old")
enter(11, "Old North", {"s"}, {s = 10}, "Old")
check("discovery falls back to set_position when place is absent",
  native._calls.set_position > 0 and mapper.get_room(11).y == -1)

-- Use a fresh full Phase 3 store for editor coverage.
mapper.on_unload()
native = fake_map.new()
_G.map = native
ri.id, ri.name, ri.exits, ri.destinations = nil, nil, {}, {}
change_callbacks, info_callbacks = {}, {}
package.loaded.mapper = nil
mapper = require("mapper")
mapper.on_load()
local editor_timer_starts, editor_timer_cancels = timer_after_calls, timer_cancel_calls
check("editor Lua verb aliases are available",
  type(mapper.dig) == "function" and type(mapper.delete) == "function"
    and type(mapper.rename) == "function" and type(mapper.set_area) == "function"
    and type(mapper.set_note) == "function" and type(mapper.set_terrain) == "function"
    and type(mapper.unplace) == "function")
enter(100, "Editor", {}, {}, "Town")
enter(101, "Target", {}, {}, "Town")
enter(102, "Blocker", {}, {}, "Town")
check("native room writes never schedule legacy mapper json autosave",
  timer_after_calls == editor_timer_starts
    and timer_cancel_calls == editor_timer_cancels
    and pending_timer_count() == 0)
local autosaves = store_save_count
output = {}
check("native mode never writes legacy mapper json",
  not run_pending_timer() and store_save_count == autosaves
    and pending_timer_count() == 0 and not output_has("[mapper] Saved"),
  table.concat(output, "\n"))
local stored_move = assert(native.add_room({
  ext_id = "103", name = "Stored move", area = "Town", x = 9, y = 9, z = 0,
  user_data = { mapper = { layer = "default" } },
}))
local stored_link = assert(native.add_room({
  ext_id = "104", name = "Stored link", area = "Town", x = 10, y = 9, z = 0,
  user_data = { mapper = { layer = "default" } },
}))
assert(mapper.move_room({room_id = 101, x = 2, y = 0, z = 0, force = true}))
assert(mapper.move_room({room_id = 102, x = 3, y = 0, z = 0, force = true}))
enter(100, "Editor", {}, {}, "Town")

command("weight 7")
local weighted_store = native.room_by_ext("100")
check("map weight updates native and in-memory room state",
  native.get_room(weighted_store).weight == 7
    and mapper.get_room(100).weight == 7)
assert(native.update_room(weighted_store, {
  terrain = "external terrain",
  user_data = { mapper = { layer = "default" }, external_writer = "kept" },
}))
enter(100, "Editor", {}, {}, "Town")
check("Room.Info preserves live native weight terrain and user data",
  native.get_room(weighted_store).weight == 7
    and native.get_room(weighted_store).terrain == "external terrain"
    and native.get_room(weighted_store).user_data.external_writer == "kept"
    and mapper.get_room(100).weight == 7
    and mapper.get_room(100).terrain == "external terrain"
    and mapper.get_room(100).user_data.external_writer == "kept")

local floor_room = mapper.get_room(100)
local floor_x, floor_y = floor_room.x, floor_room.y
-- A placed legacy snapshot may not carry the native z even though its layer
-- identifies the floor. Undo must derive z rather than treating it as unplaced.
floor_room._store_z = nil
assert(mapper.move_room({x = floor_x, y = floor_y, z = 3, force = true}))
local floor_stored = native.get_room(weighted_store)
check("floor-changing move persists its native mapper layer",
  floor_stored.z == 3 and floor_stored.user_data.mapper.layer == "z_3")
assert(mapper.undo())
floor_stored = native.get_room(weighted_store)
check("floor-changing move undo restores native z and mapper layer",
  floor_stored.x == floor_x and floor_stored.y == floor_y
    and floor_stored.z == 0
    and floor_stored.user_data.mapper.layer == "default",
  tostring(floor_stored.z) .. "/"
    .. tostring(floor_stored.user_data.mapper.layer))
assert(mapper.redo())
floor_stored = native.get_room(weighted_store)
check("floor-changing move redo restores native z and mapper layer",
  floor_stored.z == 3 and floor_stored.user_data.mapper.layer == "z_3")
assert(mapper.undo())
mapper.on_unload()
change_callbacks, info_callbacks = {}, {}
package.loaded.mapper = nil
mapper = require("mapper")
mapper.on_load()
floor_stored = native.get_room(weighted_store)
check("undone floor and mapper layer survive mapper reload",
  floor_stored.z == 0 and floor_stored.user_data.mapper.layer == "default"
    and mapper.get_room(100)._store_z == 0
    and mapper.get_room(100).layer == "default")
enter(100, "Editor", {}, {}, "Town")

local ok, info = mapper.move_room({x = 1, y = 2, z = 1})
check("M.move_room moves current room absolutely and synchronizes z/layer",
  ok and info.z == 1 and mapper.current_room().x == 1
    and mapper.current_room().layer == "z_1")
assert(mapper.move_room(100, "e", {force = true}))
check("M.move_room supports specified-room relative movement",
  mapper.get_room(100).x == 2 and mapper.get_room(100).y == 2)
local hydrated_move, hydrated_info = mapper.move_room(103, {x = 7, y = 8, z = 0},
  {force = true})
check("M.move_room hydrates an explicit stored room",
  hydrated_move and hydrated_info.x == 7 and mapper.get_room(103).x == 7
    and native.get_room(stored_move).x == 7)
local current_x, current_y = mapper.current_room().x, mapper.current_room().y
local unknown_move, unknown_move_err = mapper.move_room(999, 4, 5)
check("M.move_room does not reinterpret an unknown explicit room as current",
  unknown_move == nil and unknown_move_err == "unknown room 999"
    and mapper.current_room().x == current_x and mapper.current_room().y == current_y,
  unknown_move_err)
local unknown_string_move, unknown_string_err = mapper.move_room("998", "n")
check("M.move_room recognizes a numeric string as an explicit room id",
  unknown_string_move == nil and unknown_string_err == "unknown room 998",
  unknown_string_err)
local both_ok, both_err = mapper.move_room({x = 0, y = 0, force = true, spiral = true})
check("M.move_room rejects force plus spiral",
  both_ok == nil and both_err:find("mutually exclusive", 1, true), both_err)

assert(mapper.move_room({x = 0, y = 0, z = 0, force = true}))
assert(mapper.move_room({room_id = 101, x = 1, y = 0, z = 0, force = true}))
local blocked, blocked_err, blocked_info = mapper.move_room({x = 1, y = 0, z = 0})
check("M.move_room returns collision details", blocked == nil
  and blocked_err == "position occupied" and blocked_info.collided_with ~= nil)
local spiral_ok, spiral_info = mapper.move_room({x = 1, y = 0, z = 0, spiral = true})
check("M.move_room supports spiral collision resolution",
  spiral_ok and spiral_info.shifted and mapper.current_room().x == 0)
assert(mapper.undo())
check("undo restores exact prior coordinates", mapper.current_room().x == 0
  and mapper.current_room().y == 0 and mapper.current_room()._store_z == 0)

assert(mapper.link_rooms(100, "portal", 101,
  {oneway = true, command = "enter portal", weight = 7, locked = true}))
local sid100, sid101 = native.room_by_ext("100"), native.room_by_ext("101")
local portal = native.get_room(sid100).exits.portal
check("M.link_rooms stores special-exit metadata",
  portal.to == sid101 and portal.command == "enter portal"
    and portal.weight == 7 and portal.locked == true)
handed = {}
local walk_ok = mapper.walk_to_room(101, {avoid_locked = false})
check("walk_to_room executes special exit commands",
  walk_ok and handed[1] and handed[1][1] == "enter portal")
handed = {}
assert(mapper.go_to_room(101, {avoid_locked = false}))
check("go_to_room aliases click-to-walk behavior", handed[1][1] == "enter portal")
command("status")
check("room info displays special exit commands", output_has("portal (enter portal)"),
  table.concat(output, "\n"))
command("go 101 --locked --show")
check("route printing displays special exit commands", output_has("Route: enter portal"))
handed = {}
command("go 101 --locked")
check("map go executes special exit commands", handed[1] and handed[1][1] == "enter portal")

assert(mapper.undo())
check("undo reverts a link including in-memory state",
  native.get_room(sid100).exits.portal == nil
    and mapper.get_room(100).connections.portal == nil)

assert(mapper.link_rooms(100, "e", 101, {}))
check("M.link_rooms is bidirectional by default",
  native.get_room(sid100).exits.e.to == sid101
    and native.get_room(sid101).exits.w.to == sid100)
enter(100, "Editor", {}, {}, "Town")
enter(101, "Target", {}, {}, "Town")
local persisted_forward = native.get_room(sid100).exits.e
local persisted_reverse = native.get_room(sid101).exits.w
check("manual bidirectional exits survive Room.Info for both rooms",
  mapper.get_room(100).connections.e == 101
    and mapper.get_room(101).connections.w == 100
    and persisted_forward and persisted_forward.user_data.mapper.manual == true
    and persisted_reverse and persisted_reverse.user_data.mapper.manual == true)
assert(mapper.unlink_rooms(100, "e", {}))
check("M.unlink_rooms removes both directions by default",
  native.get_room(sid100).exits.e == nil and native.get_room(sid101).exits.w == nil)
assert(mapper.undo())
check("undo restores an unlinked pair exactly",
  native.get_room(sid100).exits.e.to == sid101
    and native.get_room(sid101).exits.w.to == sid100)

enter(100, "Editor", {}, {}, "Town")
command("link n 101")
enter(100, "Editor", {}, {}, "Town")
enter(101, "Target", {}, {}, "Town")
check("map link exits survive Room.Info for both rooms",
  mapper.get_room(100).connections.n == 101
    and mapper.get_room(101).connections.s == 100
    and native.get_room(sid100).exits.n.user_data.mapper.manual == true
    and native.get_room(sid101).exits.s.user_data.mapper.manual == true)
enter(100, "Editor", {}, {}, "Town")
command("unlink n")

local hydrated_link = mapper.link_rooms(100, "stored", 104, {oneway = true})
check("M.link_rooms hydrates a stored but unloaded destination",
  hydrated_link and mapper.get_room(104) ~= nil
    and native.get_room(sid100).exits.stored.to == stored_link)
assert(mapper.unlink_rooms(100, "stored", {oneway = true}))

assert(mapper.link_rooms(100, "gate", 101,
  {oneway = true, command = "enter old gate"}))
assert(mapper.link_rooms(100, "gate", 101, {oneway = true}))
check("relink without command refreshes in-memory exit details from store",
  mapper.get_room(100).exit_details.gate.command == "enter old gate")
assert(mapper.unlink_rooms(100, "gate", {oneway = true}))

-- Quoted command parsing and explicit reverse direction.
command([[link "enter portal" 101 --reverse "leave portal" --command "enter portal"]])
check("map link parses quoted multi-word keys and commands",
  native.get_room(sid100).exits["enter portal"].command == "enter portal"
    and native.get_room(sid101).exits["leave portal"].to == sid100)
command([[unlink "enter portal" --reverse "leave portal"]])
check("map unlink parses quoted multi-word keys",
  native.get_room(sid100).exits["enter portal"] == nil
    and native.get_room(sid101).exits["leave portal"] == nil)
command([[link 'enter portal' 101 --reverse 'leave portal']])
check("map link keeps single-quoted multi-word arguments working",
  native.get_room(sid100).exits["enter portal"] ~= nil
    and native.get_room(sid101).exits["leave portal"] ~= nil)
command([[unlink 'enter portal' --reverse 'leave portal']])
command([[link "climb rope" 101 --oneway]])
check("map link --oneway leaves no inferred reverse exit",
  native.get_room(sid100).exits["climb rope"] ~= nil)
command([[unlink "climb rope" --oneway]])
check("map unlink --oneway removes only the named exit",
  native.get_room(sid100).exits["climb rope"] == nil)

command("move 1 0")
check("map move reports a collision and suggestions",
  output_has("--force") and output_has("--spiral"), table.concat(output, "\n"))
command("move 1 0 --force")
check("map move --force permits stacking", mapper.current_room().x == 1)
command("move w --force")
check("map move relative direction works", mapper.current_room().x == 0)
command("move 4 5 2 --spiral")
check("map move absolute z works", mapper.current_room().x == 4
  and mapper.current_room().y == 5 and mapper.current_room()._store_z == 2)
command("move 0 0 --force --spiral")
check("map move rejects the invalid flag combination",
  output_has("cannot be used together"), table.concat(output, "\n"))

local command_room = mapper.current_room()
local before_command_move = {
  x = command_room.x, y = command_room.y, z = command_room._store_z,
}
command("move 8 8 2 --force")
command("undo")
check("map undo reverts a map move command",
  mapper.current_room().x == before_command_move.x
    and mapper.current_room().y == before_command_move.y
    and mapper.current_room()._store_z == before_command_move.z)
command("link n 101")
command("undo")
check("map undo reverts a map link command",
  native.get_room(sid100).exits.n == nil
    and native.get_room(sid101).exits.s == nil)
command("unlink e")
command("undo")
check("map undo reverts a map unlink command",
  native.get_room(sid100).exits.e.to == sid101
    and native.get_room(sid101).exits.w.to == sid100)

command("redo")
check("map redo reapplies a map unlink command",
  native.get_room(sid100).exits.e == nil and native.get_room(sid101).exits.w == nil)
command("undo")

assert(mapper.rename_room(100, "Edited room"))
assert(mapper.set_room_area("New Town", 100))
enter(100, "Editor", {}, {}, "Town")
check("rename and area overrides survive the next Room.Info",
  mapper.get_room(100).name == "Edited room"
    and mapper.get_room(100).area == "New Town"
    and native.get_room(sid100).name == "Edited room"
    and native.get_room(sid100).area == "New Town")
assert(mapper.undo())
check("area undo restores server area but keeps the name override",
  native.get_room(sid100).area == "Town"
    and native.get_room(sid100).name == "Edited room")
assert(mapper.undo())
check("rename undo restores server name and clears both overrides",
  native.get_room(sid100).name == "Editor"
    and native.get_room(sid100).area == "Town"
    and native.get_room(sid100).user_data.mapper.name_override == nil
    and native.get_room(sid100).user_data.mapper.area_override == nil)
assert(mapper.redo())
assert(mapper.redo())
check("rename and area redo reapply both overrides",
  native.get_room(sid100).name == "Edited room"
    and native.get_room(sid100).area == "New Town")
assert(mapper.set_room_note("Remember this", 100))
assert(mapper.undo())
check("note undo restores the previous note",
  native.get_room(sid100).user_data.note == nil)
assert(mapper.redo())
check("note redo reapplies the edited note",
  native.get_room(sid100).user_data.note == "Remember this")
assert(mapper.set_room_terrain("forest", 100))
check("area note and terrain APIs persist native fields",
  native.get_room(sid100).area == "New Town"
    and native.get_room(sid100).user_data.note == "Remember this"
    and native.get_room(sid100).terrain == "forest")
assert(mapper.undo())
assert(mapper.redo())
check("terrain supports undo and redo", native.get_room(sid100).terrain == "forest")
command("note --clear")
command("terrain --clear")
check("note and terrain clear commands write NULL semantics cleanly",
  native.get_room(sid100).user_data.note == nil
    and native.get_room(sid100).terrain == nil,
  tostring(native.get_room(sid100).user_data.note) .. "/"
    .. tostring(native.get_room(sid100).terrain))

local before_unplace = native.get_room(sid100)
assert(mapper.unplace_room(100))
check("unplace clears native position", native.get_room(sid100).x == nil
  and mapper.get_room(100).x == nil and native._calls.clear_position > 0)
assert(mapper.undo())
check("unplace undo restores exact position",
  native.get_room(sid100).x == before_unplace.x
    and native.get_room(sid100).y == before_unplace.y)
assert(mapper.redo())
check("unplace redo clears the position again",
  native.get_room(sid100).x == nil and mapper.get_room(100).x == nil)
assert(mapper.undo())

local original_link_rooms = mapper.link_rooms
mapper.link_rooms = function() error("deliberate link failure") end
local failed_dig, failed_dig_err = mapper.dig_room("e", "Broken dig")
mapper.link_rooms = original_link_rooms
check("dig restores suppress_undo after a raising link",
  failed_dig == nil and tostring(failed_dig_err):find("deliberate link failure", 1, true))
assert(mapper.set_room_note("undo remains enabled", 100))
assert(mapper.undo())
check("undo remains enabled after a failed dig",
  native.get_room(sid100).user_data.note == nil)

local dug_ok, dug = mapper.dig_room("n", "Dug room", { command = "go north" })
check("dig creates, places, and links a native room", dug_ok
  and mapper.get_room(dug.id) == dug and dug.y == mapper.get_room(100).y - 1
  and native.get_room(sid100).exits.n.command == "go north")
local dug_id = dug.id
assert(mapper.undo())
check("dig undo deletes the room and incoming link",
  mapper.get_room(dug_id) == nil and native.room_by_ext(tostring(dug_id)) == nil
    and native.get_room(sid100).exits.n == nil)
assert(mapper.redo())
check("dig redo recreates room and both links",
  mapper.get_room(dug_id) ~= nil
    and native.get_room(sid100).exits.n ~= nil
    and native.get_room(native.room_by_ext(tostring(dug_id))).exits.s ~= nil)

assert(mapper.delete_room(dug_id))
check("delete removes the room and cleans incoming links",
  mapper.get_room(dug_id) == nil and native.get_room(sid100).exits.n == nil)
assert(mapper.undo())
check("delete undo restores room position and incoming/outgoing links",
  mapper.get_room(dug_id) ~= nil and native.get_room(sid100).exits.n ~= nil
    and native.get_room(native.room_by_ext(tostring(dug_id))).exits.s ~= nil)
assert(mapper.redo())
check("delete redo removes the restored room", mapper.get_room(dug_id) == nil)

enter(120, "Loose A", {"w"}, {w = 100}, "Town")
assert(mapper.unplace_room(120))
enter(100, "Editor", {}, {}, "Town")
enter(120, "Loose A", {"e"}, {e = 121}, "Town")
check("unplaced room stays unplaced when revisited",
  mapper.get_room(120).x == nil and mapper.get_room(120).y == nil
    and native.get_room(native.room_by_ext("120")).x == nil)
enter(121, "Loose B", {"w"}, {w = 120}, "Town")
check("new room reached from an unplaced room is also unplaced",
  mapper.get_room(121).x == nil and mapper.get_room(121).y == nil
    and native.get_room(native.room_by_ext("121")).x == nil,
  tostring(mapper.get_room(121).x) .. "," .. tostring(mapper.get_room(121).y)
    .. "/" .. tostring(native.get_room(native.room_by_ext("121")).x))
enter(120, "Loose A", {"e"}, {e = 121}, "Town")
local saved_speedwalk, saved_roominfo = modules.speedwalk, modules.roominfo
modules.speedwalk, modules.roominfo = nil, nil
local rendered_unplaced = pcall(mapper.render,
  { x = 0, y = 0, w = 20, h = 10 }, { show_border = false })
modules.speedwalk, modules.roominfo = saved_speedwalk, saved_roominfo
check("render tolerates an unplaced current room and neighbor", rendered_unplaced)
command("move e")
check("map move direction rejects an unplaced room cleanly",
  output_has("room is unplaced"), table.concat(output, "\n"))

mapper.on_unload()
change_callbacks, info_callbacks = {}, {}
package.loaded.mapper = nil
mapper = require("mapper")
mapper.on_load()
check("unplaced rooms remain unplaced after mapper reload",
  mapper.get_room(120).x == nil and mapper.get_room(120).y == nil
    and mapper.get_room(120)._store_z == nil
    and mapper.get_room(121).x == nil and mapper.get_room(121).y == nil,
  tostring(mapper.get_room(120).x) .. "," .. tostring(mapper.get_room(120).y)
    .. "," .. tostring(mapper.get_room(120)._store_z) .. "/"
    .. tostring(mapper.get_room(121).x) .. "," .. tostring(mapper.get_room(121).y))
enter(100, "Editor", {}, {}, "Town")

command("rename --id 100 Command Room")
command("area Command Area")
command("note command note")
command("terrain road")
check("rename area note and terrain commands are wired",
  mapper.get_room(100).name == "Command Room"
    and mapper.get_room(100).area == "Command Area"
    and mapper.get_room(100).user_data.note == "command note"
    and mapper.get_room(100).terrain == "road")
command("rename 2 Towers")
check("rename treats a leading number as part of the current room name",
  mapper.get_room(100).name == "2 Towers")
command("rename --id 100 Command Room")
command("status")
check("status displays editor metadata", output_has("Area: Command Area")
  and output_has("Terrain: road") and output_has("Note: command note"))
native._set_writer_stats({ pending_writes = 2, commit_count = 7,
  dirty = true, writer_healthy = true })
command("stats")
check("stats displays native writer telemetry", output_has("Pending writes: 2")
  and output_has("Dirty: true") and output_has("Writer healthy: true")
  and output_has("Commit count: 7"))
local flushes = native._calls.flush
command("save")
check("map save flushes native writer and confirms the explicit save",
  native._calls.flush == flushes + 1 and output_has("[mapper] Saved"))
local disconnect_flushes = native._calls.flush
output = {}
local disconnected = mapper.on_disconnect()
check("on_disconnect leaves native writer flushing to core",
  disconnected and native._calls.flush == disconnect_flushes
    and pending_timer_count() == 0 and not output_has("[mapper] Saved"),
  table.concat(output, "\n"))

local real_incoming = native.incoming
native.incoming = function() error("incoming unavailable") end
local delete_called, delete_ok, delete_err = pcall(mapper.delete_room, 101)
native.incoming = real_incoming
check("delete handles a raising native incoming query",
  delete_called and delete_ok == nil
    and tostring(delete_err):find("incoming unavailable", 1, true))

enter(110, "King's Road", {}, {}, "Town")
enter(111, "King's Queen's", {}, {}, "Town")
enter(100, "Editor", {}, {}, "Town")
assert(mapper.link_rooms(100, "road", 110, {oneway = true}))
assert(mapper.link_rooms(100, "queens", 111, {oneway = true}))
command("find King's Road")
check("map find treats a mid-word apostrophe literally",
  output_has("King's Road") and not output_has("unterminated quote"),
  table.concat(output, "\n"))
command("find King's Queen's")
check("map find preserves multiple mid-word apostrophes",
  output_has("King's Queen's") and not output_has("unterminated quote"),
  table.concat(output, "\n"))
handed = {}
command("go King's Road")
check("map go accepts an apostrophe in an unquoted room name",
  handed[1] and handed[1][1] == "road", table.concat(output, "\n"))
handed = {}
command("go King's Queen's")
check("map go accepts multiple apostrophes in an unquoted room name",
  handed[1] and handed[1][1] == "queens", table.concat(output, "\n"))
enter(110, "King's Road", {}, {}, "Town")
command("wp Bob's")
enter(111, "King's Queen's", {}, {}, "Town")
command("wp King's Queen's")
local apostrophe_waypoints = {}
for _, waypoint in ipairs(mapper.list_waypoints()) do
  apostrophe_waypoints[waypoint.name] = waypoint.room_id
end
check("map wp accepts apostrophes and unquoted multi-word names",
  apostrophe_waypoints["Bob's"] == 110
    and apostrophe_waypoints["King's Queen's"] == 111)
enter(100, "Editor", {}, {}, "Town")

-- The stack retains exactly the newest 50 edits.
while mapper.undo() do end
for i = 1, 51 do
  assert(mapper.move_room({x = i + 20, y = 0, z = 0, force = true}))
end
local undone = 0
while mapper.undo() do undone = undone + 1 end
check("undo stack is bounded to 50 entries", undone == 50, undone)
local empty, empty_err = mapper.undo()
check("empty undo is explicit", empty == nil and empty_err == "nothing to undo")
command("undo")
check("map undo reports nothing to undo", output_has("nothing to undo"))

assert(mapper.move_room({x = 30, y = 30, z = 0, force = true}))
character_name = "Bob"
mapper.shared_id_rooms()
local switched_undo, switched_err = mapper.undo()
check("character switches reset the undo stack",
  switched_undo == nil and switched_err == "nothing to undo", switched_err)
character_name = "Alice"
mapper.shared_id_rooms()
assert(mapper.move_room({room_id = 100, x = 31, y = 31, z = 0, force = true}))
assert(mapper.clear())
local cleared_undo, cleared_err = mapper.undo()
check("M.clear resets the undo stack",
  cleared_undo == nil and cleared_err == "nothing to undo", cleared_err)

print = real_print
if failures > 0 then os.exit(1) end
print("ALL PASS")
