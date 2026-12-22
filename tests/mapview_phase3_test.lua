-- Mapper v2 Phase 3 native viewport and pointer interaction tests.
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

local native = fake_map.new()
local current_store = assert(native.add_room({
  ext_id = "100", name = "Current", area = "Town", x = 0, y = 0, z = 0,
}))
local east_store = assert(native.add_room({
  ext_id = "101", name = "East", area = "Town", x = 1, y = 0, z = 0,
}))
local unreachable_store = assert(native.add_room({
  ext_id = "102", name = "Unreachable", area = "Town", x = -1, y = -1, z = 0,
}))
local upper_store = assert(native.add_room({
  ext_id = "103", name = "Upper", area = "Town", x = 0, y = 0, z = 1,
}))
local other_store = assert(native.add_room({
  ext_id = "104", name = "Other area", area = "Other", x = 0, y = 0, z = 0,
}))
local portal_store = assert(native.add_room({
  ext_id = "105", name = "Portal end", area = "Town", x = 1, y = 1, z = 0,
}))
assert(native.add_room({ext_id = "200", name = "Low", area = "Floors", x = 0, y = 0, z = -1}))
assert(native.add_room({ext_id = "201", name = "Two A", area = "Floors", x = 0, y = 0, z = 2}))
assert(native.add_room({ext_id = "202", name = "Two B", area = "Floors", x = 1, y = 0, z = 2}))
assert(native.add_room({ext_id = "203", name = "Three A", area = "Floors", x = 0, y = 0, z = 3}))
assert(native.add_room({ext_id = "204", name = "Three B", area = "Floors", x = 1, y = 0, z = 3}))
assert(native.add_room({ext_id = "210", name = "Zero", area = "ZeroPref", x = 0, y = 0, z = 0}))
assert(native.add_room({ext_id = "211", name = "High A", area = "ZeroPref", x = 0, y = 0, z = 5}))
assert(native.add_room({ext_id = "212", name = "High B", area = "ZeroPref", x = 1, y = 0, z = 5}))
assert(native.link(current_store, "e", east_store, { bidirectional = false }))
assert(native.add_exit(current_store, "portal", {
  to = portal_store, command = "enter portal",
}))
assert(native.add_exit(current_store, "u", { to = upper_store }))
assert(native.add_exit(current_store, "w", { to = other_store }))

-- Verify the fake exposes the exact map.view fields consumed by mapview.
local payload = assert(native.view("Town", 0, 0, 0, 5, 5, { max_rooms = 100 }))
local exits = {}
for _, exit in ipairs(payload.exits) do exits[exit.dir] = exit end
check("map.view returns viewport identity and exact bounds",
  payload.area_id == 1 and payload.area == "Town" and payload.z == 0
    and payload.bounds.x1 == -2 and payload.bounds.y1 == -2
    and payload.bounds.x2 == 2 and payload.bounds.y2 == 2)
check("map.view marks an in-view positioned exit",
  exits.e and exits.e.from_id == current_store and exits.e.to_id == east_store
    and exits.e.in_view == true and exits.e.cross_z == false
    and exits.e.cross_area == false and exits.e.to_x == 1
    and exits.e.to_y == 0 and exits.e.to_z == 0 and exits.e.to_area_id == 1)
check("map.view carries special exit command metadata",
  exits.portal and exits.portal.command == "enter portal"
    and exits.portal.weight == 1 and exits.portal.locked == false
    and exits.portal.door == 0)
check("map.view marks cross-z exits and destination coordinates",
  exits.u and exits.u.in_view == false and exits.u.cross_z == true
    and exits.u.cross_area == false and exits.u.to_z == 1)
check("map.view marks cross-area exits and destination area",
  exits.w and exits.w.in_view == false and exits.w.cross_area == true
    and exits.w.cross_z == false and exits.w.to_area_id == 2)

local partial_store = assert(native.add_room({
  ext_id = "106", name = "Partial", area = "Town", x = 2, z = 0,
}))
assert(native.add_exit(current_store, "mist", { to = partial_store }))
payload = assert(native.view("Town", 0, 0, 0, 5, 5))
for _, exit in ipairs(payload.exits) do exits[exit.dir] = exit end
check("map.view omits all destination position fields for partial coordinates",
  exits.mist and exits.mist.to_x == nil and exits.mist.to_y == nil
    and exits.mist.to_z == nil and exits.mist.to_area_id == nil)
assert(native.remove_exit(current_store, "mist"))

-- A mismatched reverse exit must survive bidirectional unlink.
assert(native.link(east_store, "n", unreachable_store, { bidirectional = false }))
assert(native.link(current_store, "s", east_store, { bidirectional = false }))
local removed, reverse_removed = native.unlink(current_store, "s", {
  bidirectional = true, reverse_dir = "n",
})
check("bidirectional unlink preserves a reverse exit targeting another room",
  removed == true and reverse_removed == false
    and native.get_room(east_store).exits.n.to == unreachable_store)

local saved
store = {
  load = function() end, get = function() return saved end,
  set = function(value) saved = value end, save = function() end,
}

local drawn = {}
ui = {
  box = function() end,
  rect = function(x, y, w, h) return { x = x, y = y, w = w, h = h } end,
  text = function(r, s) drawn[#drawn + 1] = { r = r, s = s } end,
  text_ansi = function(r, s) drawn[#drawn + 1] = { r = r, s = s } end,
}

local walk_attempts, walks = {}, {}
local mapper = {
  current_room = function()
    return { id = 100, name = "Current", connections = { e = 101 } }
  end,
  get_room = function(id)
    if id == 100 then return { id = 100, connections = { e = 101 } } end
    return { id = id, connections = {} }
  end,
  get_freshness = function() return 0 end,
  list_waypoints = function() return {} end,
  store_available = function() return true end,
  walk_to_room = function(room_id, opts)
    walk_attempts[#walk_attempts + 1] = { room_id = room_id, opts = opts }
    if room_id ~= 101 then return nil, "unreachable" end
    walks[#walks + 1] = room_id
    return true
  end,
  render = function() end,
}
local roominfo = {
  room = function() return "Current" end,
  area = function() return "Town" end,
  exits_string = function() return "" end,
  monsters = function() return {} end,
  players = function() return {} end,
  items = function() return {} end,
  is_synced = function() return true end,
  room_id = function() return 100 end,
}
plugin = { get = function(name)
  return ({ mapper = mapper, roominfo = roominfo })[name]
end }
_G.map = native

local command_spec
local command_stub = {
  register = function(spec) command_spec = spec; return 1 end,
  unregister = function() return true end,
}
require = plugin_require.test_env(nil, { command = command_stub })
package.loaded.mapview = nil
local mapview = require("mapview")
mapview.on_load()

local function strip(text) return (text:gsub("\027%[[0-9;]*m", "")) end
local function render(rect, opts)
  drawn = {}
  mapview.render(rect or { x = 0, y = 0, w = 11, h = 11 },
    opts or { show_border = false })
  local plain, raw = {}, {}
  for _, line in ipairs(drawn) do
    plain[#plain + 1], raw[#raw + 1] = strip(line.s), line.s
  end
  return table.concat(plain, "\n"), table.concat(raw, "\n")
end

local plain, raw = render()
check("native viewport renders current and stored rooms",
  plain:find("@", 1, true) and plain:find("O", 1, true), plain)
check("native viewport renders ordinary room corridors",
  raw:find("\027[38;2;50;90;85m-", 1, true) ~= nil, plain)
check("native viewport renders special-exit markers",
  raw:find("\027[38;2;230;160;90m!", 1, true) ~= nil, plain)
check("native viewport renders cross-z markers",
  raw:find("\027[38;2;170;140;230m^", 1, true) ~= nil, plain)
check("native viewport renders cross-area markers",
  raw:find("\027[38;2;100;200;150mA", 1, true) ~= nil, plain)
check("native map.view is used when available", native._calls.view > 0)

local real_view = native.view
native.view = nil
mapview.on_load()
local box_calls = native._calls.rooms_in_box
plain = render()
check("rooms_in_box fallback renders when map.view is absent",
  native._calls.rooms_in_box > box_calls and plain:find("@", 1, true)
    and plain:find("O", 1, true), plain)
native.view = real_view
mapview.on_load()

local captured
native.view = function(...)
  captured = {...}
  return real_view(...)
end
render()
check("native viewport starts centered on the current room and floor",
  captured and captured[2] == 0 and captured[3] == 0 and captured[4] == 0)
assert(mapview.pan(2, -3))
render()
check("pan offsets the native viewport center",
  captured[3] == 2 and captured[4] == -3)
assert(mapview.change_floor(1))
render()
check("floor up renders z plus one", captured[2] == 1)
assert(mapview.change_floor(-1))
render()
check("floor down renders z minus one from the displayed floor", captured[2] == 0)
assert(mapview.recenter())
render()
local viewport = mapview.viewport_state()
check("recenter clears pan and floor offsets",
  viewport.dx == 0 and viewport.dy == 0 and viewport.floor == 0
    and captured[2] == 0 and captured[3] == 0 and captured[4] == 0)

command_spec.handler("pan 1 2")
command_spec.handler("floor up")
viewport = mapview.viewport_state()
check("mapview pan and floor commands update viewport state",
  viewport.dx == 1 and viewport.dy == 2 and viewport.floor == 1)
command_spec.handler("recenter")
viewport = mapview.viewport_state()
check("mapview recenter command resets viewport state",
  viewport.dx == 0 and viewport.dy == 0 and viewport.floor == 0)

local areas = mapview.areas()
local areas_by_name = {}
for _, area in ipairs(areas) do areas_by_name[area.name] = area end
check("mapview areas exposes placed counts",
  areas_by_name.Town.placed >= 5 and areas_by_name.Other.placed == 1)
local levels = mapview.z_levels("Town")
check("mapview z_levels exposes sorted native floor bounds",
  #levels == 2 and levels[1].z == 0 and levels[2].z == 1
    and levels[1].x1 == -1 and levels[1].x2 == 1)
assert(mapview.set_area("Other"))
plain = render()
viewport = mapview.viewport_state()
check("set_area centers and renders another area",
  viewport.area == "Other" and viewport.z == 0 and captured[1] == "Other"
    and plain:find("O", 1, true), plain)
local real_current_room = mapper.current_room
mapper.current_room = function() return { id = 106, name = "Partial current" } end
plain = render()
check("area browsing renders while current room is unplaced",
  captured[1] == "Other" and plain:find("O", 1, true), plain)
mapper.current_room = function() return { id = 999, name = "Not stored" } end
plain = render()
check("area browsing renders while current room is absent from store",
  captured[1] == "Other" and plain:find("O", 1, true), plain)
mapper.current_room = real_current_room
assert(mapview.set_area("Floors"))
check("set_area chooses the busiest floor and lowest z on ties",
  mapview.viewport_state().z == 2, mapview.viewport_state().z)
assert(mapview.set_area("ZeroPref"))
check("set_area prefers z zero even when another floor is busier",
  mapview.viewport_state().z == 0, mapview.viewport_state().z)
assert(mapview.set_area("Other"))
assert(mapview.set_floor(0))
assert(mapview.change_floor(1))
render()
check("area browsing changes absolute z levels", captured[1] == "Other" and captured[2] == 1)
assert(mapview.recenter())
render()
check("recenter returns to player area and floor",
  captured[1] == "Town" and captured[2] == 0)
local real_z_levels = native.z_levels
native.z_levels = nil
levels = mapview.z_levels("Town")
check("z-level browsing falls back without map.z_levels",
  #levels == 2 and levels[1].z == 0 and levels[2].z == 1)
native.z_levels = real_z_levels
local real_areas, real_area_rooms, real_get_room = native.areas,
  native.area_rooms, native.get_room
native.areas = function() return {{ id = 1, name = "Town", rooms = 1 }} end
native.area_rooms = function() error("area rooms unavailable") end
local areas_called, guarded_areas = pcall(mapview.areas)
check("areas tolerates a raising area_rooms fallback",
  areas_called and guarded_areas[1].placed == 0)
native.area_rooms = function() return {current_store} end
native.get_room = function() error("room lookup unavailable") end
areas_called, guarded_areas = pcall(mapview.areas)
check("areas tolerates a raising get_room fallback",
  areas_called and guarded_areas[1].placed == 0)
native.areas, native.area_rooms, native.get_room = real_areas, real_area_rooms, real_get_room
command_spec.handler("areas")
command_spec.handler("area Other")
command_spec.handler("floors")
command_spec.handler("floor here")
check("mapview area and floor commands select a browsed area",
  mapview.viewport_state().area == "Other")
command_spec.handler("recenter")
render()

local lookup_messages, saved_lookup_print = {}, print
mapper.current_room = function() return { id = 106, name = "Partial current" } end
print = function(message) lookup_messages[#lookup_messages + 1] = tostring(message) end
local unplaced_floor_ok = pcall(command_spec.handler, "floor here")
print = saved_lookup_print
mapper.current_room = real_current_room
check("floor here reports an unplaced current room clearly",
  unplaced_floor_ok and table.concat(lookup_messages, "\n")
    :find("current room is unplaced", 1, true) ~= nil,
  table.concat(lookup_messages, "\n"))

local function guarded_current_lookup(field)
  local original, messages = native[field], {}
  native[field] = function() error(field .. " unavailable") end
  print = function(message) messages[#messages + 1] = tostring(message) end
  mapview.recenter()
  local floor_here_ok = pcall(command_spec.handler, "floor here")
  mapview.recenter()
  local status_ok = pcall(command_spec.handler, "status")
  mapview.recenter()
  local set_floor_ok = pcall(mapview.set_floor, 2)
  print = saved_lookup_print
  native[field] = original
  mapview.recenter()
  return floor_here_ok and status_ok and set_floor_ok, table.concat(messages, "\n")
end

local guarded_room_by_ext, guarded_room_by_ext_detail =
  guarded_current_lookup("room_by_ext")
check("current-floor paths tolerate a raising room_by_ext",
  guarded_room_by_ext, guarded_room_by_ext_detail)
local guarded_get_room, guarded_get_room_detail = guarded_current_lookup("get_room")
check("current-floor paths tolerate a raising get_room",
  guarded_get_room, guarded_get_room_detail)
render()

-- Re-render after recenter. With an 11x11 pane and one info row, the current
-- room is at (4,4), east at (6,4), and the unreachable north-west room at (2,2).
render()
local function click(x, y, button)
  button = button or "left"
  local down = mapview.on_pointer({
    kind = "down", button = button, x = x, y = y, inside = true,
  })
  local up = mapview.on_pointer({
    kind = "up", button = button, x = x, y = y, inside = true,
  })
  return down, up
end

local down, up = click(6, 4)
check("left-clicking a reachable room starts mapper speedwalk",
  down == true and up == true and walks[#walks] == 101
    and walk_attempts[#walk_attempts].opts.avoid_locked == true)
local attempt_count, walk_count = #walk_attempts, #walks
down, up = click(4, 4)
check("clicking the current room reports already there without walking",
  down == true and up == true and #walk_attempts == attempt_count)
local pointer_messages, saved_print = {}, print
print = function(message) pointer_messages[#pointer_messages + 1] = tostring(message) end
down, up = click(0, 0)
local info_down, info_up = click(0, 10)
print = saved_print
check("clicking an empty cell is a safe no-op",
  down == false and up == false and info_down == false and info_up == false
    and #pointer_messages == 0 and #walk_attempts == attempt_count)
down, up = click(2, 2)
check("clicking an unreachable room does not start a walk",
  down == true and up == true and #walk_attempts == attempt_count + 1
    and #walks == walk_count)
attempt_count = #walk_attempts

assert(mapview.set_area("Other"))
assert(mapview.pan(1, 0))
render()
local browsed_x, browsed_y
for _, line in ipairs(drawn) do
  local text = strip(line.s)
  local col = text:find("O", 1, true)
  if col then browsed_x, browsed_y = line.r.x + col - 1, line.r.y; break end
end
down, up = click(browsed_x, browsed_y)
check("click-to-walk uses rendered cells while panned in another area",
  down == true and up == true and #walk_attempts == attempt_count + 1
    and walk_attempts[#walk_attempts].room_id == 104)
attempt_count = #walk_attempts
assert(mapview.recenter())
assert(mapview.set_floor(1))
render()
local floor_x, floor_y
for _, line in ipairs(drawn) do
  local text = strip(line.s)
  local col = text:find("O", 1, true)
  if col then floor_x, floor_y = line.r.x + col - 1, line.r.y; break end
end
down, up = click(floor_x, floor_y)
check("click-to-walk uses rendered cells on another floor",
  down == true and up == true and #walk_attempts == attempt_count + 1
    and walk_attempts[#walk_attempts].room_id == 103)
assert(mapview.recenter())
render()
attempt_count = #walk_attempts
down, up = click(6, 4, "right")
check("non-left clicks are safe no-ops",
  down == false and up == false and #walk_attempts == attempt_count)

local pane = { x = 40, y = 5, w = 11, h = 11 }
render(pane, { show_border = true })
local east_abs_x, east_abs_y
for _, line in ipairs(drawn) do
  local text = strip(line.s)
  if text:find("@", 1, true) and text:find("O", 1, true) then
    local col = assert(text:find("O", 1, true))
    east_abs_x, east_abs_y = line.r.x + col - 1, line.r.y
    break
  end
end
local east_local_x, east_local_y = east_abs_x - pane.x, east_abs_y - pane.y
attempt_count = #walk_attempts
down, up = click(east_local_x, east_local_y)
check("bordered non-zero panes use pane-local room targets",
  east_local_x >= 1 and east_local_y >= 1 and down == true and up == true
    and #walk_attempts == attempt_count + 1
    and walk_attempts[#walk_attempts].room_id == 101)
attempt_count = #walk_attempts
down, up = click(east_abs_x, east_abs_y)
check("absolute screen coordinates do not match pane-local targets",
  down == false and up == false and #walk_attempts == attempt_count)

render(pane, { show_border = true })
local pending = mapview.on_pointer({
  kind = "down", button = "left", x = east_local_x, y = east_local_y, inside = true,
})
mapview.on_unload()
local after_unload = mapview.on_pointer({
  kind = "up", button = "left", x = east_local_x, y = east_local_y, inside = true,
})
check("mapview unload clears pointer targets and pending presses",
  pending == true and after_unload == false and #walk_attempts == attempt_count)

native.view = real_view
print = real_print
if failures > 0 then os.exit(1) end
print("ALL PASS")
