-- Mapper v2 Phase 2 pathfinding, travel, and map-editing tests.
package.path = "tests/?.lua;tests/?/init.lua;3scapes/?.lua;generic/?.lua;" .. package.path
local plugin_require = dofile("tests/support/plugin_require.lua")
local fake_map = require("support.fake_map")

local failures = 0
local real_print = print
local function check(name, ok, detail)
  if ok then real_print("CASE " .. name .. ": PASS") else
    failures = failures + 1
    real_print("CASE " .. name .. ": FAIL"
      .. (detail and (" - " .. tostring(detail)) or ""))
  end
end

-- The fake models the engine route contract independently of mapper.
local model = fake_map.new()
local ma = assert(model.add_room({ext_id = "a", name = "A"}))
local mb = assert(model.add_room({ext_id = "b", name = "B", weight = 3}))
assert(model.add_exit(ma, "portal", {to = mb, command = "enter portal", weight = 2}))
local model_route = assert(model.path(ma, mb))
check("fake map path returns engine result shape",
  model_route.steps[1] == "enter portal" and model_route.dirs[1] == "portal"
    and model_route.rooms[1] == ma and model_route.rooms[2] == mb
    and model_route.cost == 5)
check("fake map same-room path is empty", #assert(model.path(ma, ma)).steps == 0)
assert(model.set_exit_locked(ma, "portal", true))
check("fake map skips locked exits by default", model.path(ma, mb) == nil)
check("fake map can include locked exits", assert(model.path(ma, mb,
  {avoid_locked = false})).cost == 5)
check("fake map enforces path limits", model.path(ma, mb,
  {avoid_locked = false, max_cost = 4}) == nil)
assert(model.set_exit_locked(ma, "portal", false))
assert(model.set_room_locked(mb, true))
check("fake map skips FLAG_LOCKED destination rooms", model.path(ma, mb) == nil)
assert(model.set_room_locked(mb, false))
assert(model.add_exit(ma, "portal", {door = 3}))
check("fake map skips door-3 exits", model.path(ma, mb) == nil)
assert(model.add_exit(ma, "portal", {door = 0}))
local bad_opts = pcall(model.path, ma, mb, {avoid_locked = "yes"})
check("fake map validates path options", bad_opts == false)
local _, unknown_from_err = model.path(9999, mb)
local _, unknown_to_err = model.path(ma, 9999)
check("fake map path matches native unknown-room errors",
  unknown_from_err == "unknown from room" and unknown_to_err == "unknown to room",
  tostring(unknown_from_err) .. "; " .. tostring(unknown_to_err))

local clock = 1000
lera = {time = function() clock = clock + 1; return clock end}
local saved
store = {
  load = function() end,
  get = function() return saved end,
  set = function(value) saved = value end,
  save = function() end,
}
ui = {
  box = function() end,
  rect = function(x, y, w, h) return {x = x, y = y, w = w, h = h} end,
  text = function() end,
}

local ri = {id = nil, name = nil, area = nil, exits = {}, destinations = {}, raw = nil}
local change_callbacks, info_callbacks = {}, {}
local roominfo = {
  room_id = function() return ri.id end,
  room = function() return ri.name end,
  area = function() return ri.area end,
  exits = function() return ri.exits end,
  exit_destinations = function() return ri.destinations end,
  info = function()
    return {room_id = ri.id, room = ri.name, area = ri.area, exits = ri.exits,
      raw = ri.raw}
  end,
  is_synced = function() return ri.id ~= nil end,
  on_room_change = function(fn) change_callbacks[#change_callbacks + 1] = fn; return #change_callbacks end,
  off_room_change = function() return true end,
  on_room_info = function(fn) info_callbacks[#info_callbacks + 1] = fn; return #info_callbacks end,
  off_room_info = function() return true end,
}

local handed = {}
local speedwalk_stub = {
  run_commands = function(commands)
    local copy = {}
    for i, command in ipairs(commands) do copy[i] = command end
    handed[#handed + 1] = copy
    return true
  end,
}
local modules = {roominfo = roominfo, speedwalk = speedwalk_stub}
plugin = {get = function(name) return modules[name] end}

local command_spec
local command_stub = {
  register = function(spec) command_spec = spec; return 1 end,
  unregister = function() return true end,
}
local sandbox_require = plugin_require.test_env(nil, {command = command_stub})
require = sandbox_require

local output = {}
print = function(...)
  local parts = {}
  for i = 1, select("#", ...) do parts[#parts + 1] = tostring(select(i, ...)) end
  output[#output + 1] = table.concat(parts, " ")
end
local function output_has(needle)
  for _, line in ipairs(output) do
    if line:find(needle, 1, true) then return true end
  end
  return false
end
local function command(text)
  output = {}
  command_spec.handler(text)
  return table.concat(output, "\n")
end

local native = fake_map.new()
_G.map = native
package.loaded.mapper = nil
local mapper = require("mapper")
mapper.on_load()

local function enter(id, name, exits, destinations, area, raw)
  local old_id, old_name = ri.id, ri.name
  ri.id, ri.name, ri.exits = id, name, exits or {}
  ri.destinations, ri.area, ri.raw = destinations or {}, area, raw
  if old_id ~= id or old_name ~= name then
    for _, callback in ipairs(change_callbacks) do callback(name, old_name) end
  end
  for _, callback in ipairs(info_callbacks) do callback(roominfo.info()) end
end

enter(100, "Start", {"n", "e", "u", "in"},
  {n = 101, e = 102, u = 103, ["in"] = 105}, "Town")
enter(101, "North Hall", {"s"}, {s = 100}, "Town")
enter(102, "East Hall", {"w"}, {w = 100}, "Town")
enter(103, "Grand Hall", {"d"}, {d = 100}, "Keep")
enter(104, "North Hall", {}, {}, "Far")
enter(105, "Hall", {"out"}, {out = 100}, "Town")
assert(mapper.set_waypoint("North", 101))
enter(100, "Start", {"n", "e", "u", "in"},
  {n = 101, e = 102, u = 103, ["in"] = 105}, "Town")

local route = assert(mapper.path(100, 101))
check("mapper.path translates GMCP ids to native store ids",
  route.steps[1] == "n" and route.cost == 2, route.cost)
check("mapper.path handles same room", #assert(mapper.path(100, 100)).steps == 0)
local waypoint_route, waypoint_room = mapper.find_path("north")
check("find_path resolves waypoint names first and case-insensitively",
  waypoint_route and waypoint_room.id == 101 and waypoint_route.steps[1] == "n")
local id_route, id_room = mapper.find_path("102")
check("find_path resolves numeric external room ids",
  id_route and id_room.id == 102 and id_route.steps[1] == "e")
local name_route, name_room = mapper.find_path("Grand Hall")
check("find_path accepts a unique exact room name",
  name_route and name_room.id == 103 and name_route.steps[1] == "u")
local exact_route, exact_room = mapper.find_path("Hall")
check("a unique exact name wins over several substring matches",
  exact_route and exact_room.id == 105 and exact_route.steps[1] == "in")
local ambiguous, ambiguous_err, matches = mapper.find_path("North Hall")
check("find_path refuses ambiguous exact room names",
  ambiguous == nil and ambiguous_err == "target name is ambiguous" and #matches == 2,
  ambiguous_err)
local unreachable, unreachable_err = mapper.find_path("104")
check("find_path reports unreachable destinations",
  unreachable == nil and unreachable_err:find("unreachable", 1, true), unreachable_err)

local sid100, sid101 = native.room_by_ext("100"), native.room_by_ext("101")
assert(native.set_exit_locked(sid100, "n", true))
check("locked route is skipped by default", mapper.find_path("101") == nil)
check("avoid_locked false includes locked route",
  assert(mapper.find_path("101", {avoid_locked = false})).steps[1] == "n")
assert(native.set_exit_locked(sid100, "n", false))

handed = {}
command("go north")
check("map go hands engine commands to speedwalk",
  handed[1] and handed[1][1] == "n" and output_has("1 steps, cost 2"),
  table.concat(output, "\n"))
speedwalk_stub.run_commands = function() return nil, "a speedwalk is already running" end
command("go 102")
check("map go reports an active-speedwalk refusal",
  output_has("Walk not started: a speedwalk is already running"), table.concat(output, "\n"))
speedwalk_stub.run_commands = function(commands)
  local copy = {}
  for i, walk_command in ipairs(commands) do copy[i] = walk_command end
  handed[#handed + 1] = copy
  return true
end
handed = {}
command("go East Hall --show")
check("map go --show prints without walking",
  #handed == 0 and output_has("[mapper] Route: e"), table.concat(output, "\n"))
command("go North Hall")
check("map go prints numbered ambiguous matches and an id hint",
  output_has("1. id=") and output_has("Use /map go <id>"), table.concat(output, "\n"))
command("go 100")
check("map go does nothing when already there", output_has("Already at Start"))

modules.speedwalk = nil
command("go 102")
check("map go without speedwalk only prints the route",
  output_has("Speedwalk is not loaded") and output_has("Route: e"))
modules.speedwalk = speedwalk_stub
local real_path = native.path
native.path = nil
command("go 102")
check("older native map degrades with the documented path message",
  output_has("pathfinding needs a Lera build with map.path (Mapper v2 phase 2)"),
  table.concat(output, "\n"))
native.path = real_path

command("lock n")
check("map lock edits the current exit", native.get_room(sid100).exits.n.locked == true)
command("unlock n")
check("map unlock edits the current exit", native.get_room(sid100).exits.n.locked == false)
command("lock")
check("map lock without a direction edits the current room",
  native.get_room(sid100).flags == native.FLAG_LOCKED)
command("unlock")
check("map unlock without a direction edits the current room",
  native.get_room(sid100).flags == 0)
command("weight 7 n")
check("map weight edits the current exit", native.get_room(sid100).exits.n.weight == 7)
command("weight 5")
check("map weight edits the current room", native.get_room(sid100).weight == 5)
command("find Hall")
check("map find includes ids, areas, route costs, and unreachable markers",
  output_has("id=101") and output_has("area=Town") and output_has("cost")
    and output_has("unreachable") and output_has("Use /map go <id>"),
  table.concat(output, "\n"))
check("map find bounds native route queries to listed results", native._calls.path <= 30,
  native._calls.path)

-- A learned shared-id destination is rejected even when addressed directly.
mapper.on_unload()
native = fake_map.new()
local suppressed_id = assert(native.add_room({ext_id = "888", name = "Generated",
  user_data = {mapper = {layer = "default"}}}))
assert(suppressed_id)
assert(native.meta_set("plugin.mapper.shared_id_rooms.unknown-character", "888"))
_G.map = native
ri.id, ri.name, ri.exits, ri.destinations = nil, nil, {}, {}
change_callbacks, info_callbacks = {}, {}
package.loaded.mapper = nil
mapper = require("mapper")
mapper.on_load()
local suppressed_route, suppressed_err = mapper.find_path("888")
check("suppressed VR destination is not routed blindly",
  suppressed_route == nil and suppressed_err == "no current room", suppressed_err)
-- With a current ordinary room, target resolution reaches the explicit VR check.
enter(100, "Start", {}, {}, "Town")
suppressed_route, suppressed_err = mapper.find_path("888")
check("suppressed VR target is reported explicitly",
  suppressed_route == nil and suppressed_err:find("suppressed", 1, true), suppressed_err)

-- A room learned as shared-id remains in the native graph, including its old
-- outgoing edge. Routes through that row must never reach speedwalk, even when
-- the caller opts into locked edges.
mapper.on_unload()
native = fake_map.new()
_G.map = native
ri.id, ri.name, ri.exits, ri.destinations, ri.raw = nil, nil, {}, {}, nil
change_callbacks, info_callbacks = {}, {}
package.loaded.mapper = nil
mapper = require("mapper")
mapper.on_load()
enter(100, "Start", {"n"}, {n = 888}, "Town")
enter(888, "Generated", {"n"}, {n = 200}, "VR")
enter(200, "Beyond", {}, {}, "Town")
enter(888, "Maze One", {"n"}, {n = 888}, "VR")
enter(888, "Maze Two", {"n"}, {n = 888}, "VR")
enter(888, "Maze Three", {"n"}, {n = 888}, "VR")
enter(100, "Start", {"n"}, {n = 888}, "Town")
local crossed_route, crossed_err = mapper.find_path("200")
check("routes cannot cross a learned shared-id VR room",
  crossed_route == nil
    and crossed_err == "route crosses suppressed shared-id VR room 888", crossed_err)
handed = {}
command("go 200")
check("map go does not walk through a learned shared-id VR room",
  #handed == 0 and output_has("route crosses suppressed shared-id VR room 888"),
  table.concat(output, "\n"))
command("go 200 --locked")
check("map go --locked keeps shared-id route suppression",
  #handed == 0 and output_has("route crosses suppressed shared-id VR room 888"),
  table.concat(output, "\n"))

-- Authoritative no_explorer suppression can leave a foreign row and foreign
-- inbound edge in the shared store. Missing working rooms are rejected too.
local noexplorer_start = assert(native.add_room({ext_id = "300", name = "Safe Start"}))
local noexplorer_mid = assert(native.add_room({ext_id = "777", name = "No Explorer"}))
local noexplorer_end = assert(native.add_room({ext_id = "400", name = "Safe End"}))
assert(native.add_exit(noexplorer_start, "n", {to = noexplorer_mid}))
assert(native.add_exit(noexplorer_mid, "n", {to = noexplorer_end}))
enter(300, "Safe Start", {"n"}, {n = 777}, "Town")
enter(400, "Safe End", {}, {}, "Town")
enter(777, "No Explorer", {"n"}, {n = 400}, "VR", {no_explorer = 1})
enter(300, "Safe Start", {"n"}, {n = 777}, "Town")
local noexplorer_route, noexplorer_err = mapper.find_path("400")
check("routes cannot cross a retained authoritative no_explorer room",
  noexplorer_route == nil and noexplorer_err == "route crosses unavailable room 777",
  noexplorer_err)

-- Activation's compatibility find() seed is capped at 500 area-less rows.
-- Numeric endpoint resolution and M.path hydrate stored rooms beyond that cap.
mapper.on_unload()
native = fake_map.new()
for i = 1, 501 do
  assert(native.add_room({ext_id = tostring(10000 + i), name = "Filler " .. i}))
end
local hidden_direct = assert(native.add_room({ext_id = "9000", name = "Hidden Direct"}))
local hidden_target = assert(native.add_room({ext_id = "9002", name = "Hidden Target"}))
local visible_start = assert(native.add_room({ext_id = "9001", name = "Visible Start",
  area = "Town"}))
assert(native.add_exit(visible_start, "n", {to = hidden_direct}))
assert(native.add_exit(visible_start, "e", {to = hidden_target}))
_G.map = native
ri.id, ri.name, ri.exits, ri.destinations, ri.raw = nil, nil, {}, {}, nil
change_callbacks, info_callbacks = {}, {}
package.loaded.mapper = nil
mapper = require("mapper")
mapper.on_load()
enter(9001, "Visible Start", {"n", "e"}, {n = 9000, e = 9002}, "Town")
local hydrated_direct, hydrated_direct_err = mapper.path(9001, 9000)
check("mapper.path hydrates an area-less endpoint beyond the activation cap",
  hydrated_direct and hydrated_direct.steps[1] == "n", hydrated_direct_err)
local hydrated_route, hydrated_room = mapper.find_path("9002")
check("numeric target resolution hydrates an area-less room beyond the activation cap",
  hydrated_route and hydrated_route.steps[1] == "e" and hydrated_room.id == 9002,
  hydrated_room)

-- Legacy mode retains waypoints but path/edit commands degrade without raising.
mapper.on_unload()
_G.map = nil
saved = {
  rooms = { ["1"] = {id = 1, name = "Legacy", area = "Old", exits = {},
    connections = {}, layer = "default"} },
  waypoints = {home = 1},
}
ri.id, ri.name, ri.area, ri.exits, ri.destinations = 1, "Legacy", "Old", {}, {}
change_callbacks, info_callbacks = {}, {}
package.loaded.mapper = nil
mapper = require("mapper")
mapper.on_load()
check("waypoints still resolve in legacy mode", mapper.get_waypoint("home").id == 1)
command("go home")
check("legacy map go degrades gracefully", output_has("pathfinding needs a Lera build"))
command("lock")
check("legacy lock degrades gracefully", output_has("locks and weights need a Lera build"))

print = real_print
if failures > 0 then os.exit(1) end
print("ALL PASS")
