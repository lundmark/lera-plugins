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
check("clicking the current room is a safe no-op",
  down == false and up == false and #walk_attempts == attempt_count)
down, up = click(0, 0)
check("clicking an empty cell is a safe no-op",
  down == false and up == false and #walk_attempts == attempt_count)
down, up = click(2, 2)
check("clicking an unreachable room does not start a walk",
  down == true and up == true and #walk_attempts == attempt_count + 1
    and #walks == walk_count)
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
