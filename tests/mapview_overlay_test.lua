-- Store-backed known-room overlay tests for mapview.
package.path = "3scapes/?.lua;generic/?.lua;" .. package.path
local plugin_require = dofile("tests/support/plugin_require.lua")

-- Exercise the exported flag rather than relying on its current numeric value.
map = { FLAG_VIRTUAL = 4 }

local failures = 0
local function check(name, ok, detail)
  if ok then print("CASE " .. name .. ": PASS") else
    failures = failures + 1
    print("CASE " .. name .. ": FAIL" .. (detail and (" - " .. tostring(detail)) or ""))
  end
end

local saved
store = {
  load = function() end, get = function() return saved end,
  set = function(v) saved = v end, save = function() end,
}

local grid = { "  O  ", "  |  ", "  @  " }
local minimap = {
  has_map = function() return true end,
  get_map_lines = function() return grid end,
  get_player_position = function() return { row = 3, col = 3 } end,
  glyph_class = function(c)
    if c == "@" then return "you" end
    if c == "O" then return "room" end
    if c == "|" or c == "-" or c == "/" or c == "\\" then return "link" end
    if c == " " then return "blank" end
    return "other"
  end,
  is_room_cell = function(c) return c == "@" or c == "O" end,
  room_name = function() return "" end,
}

local version, query_calls, freshness_calls, shared_id_calls = 1, 0, 0, 0
local store_rooms = {
  { id = 11, ext_id = "301", name = "Square", area = "Town",
    x = 0, y = 0, z = 0, flags = 0,
    exits = {{ dir = "n", to = 12 }} },
  -- The MUD shows room 302 due north, while step-counted store geometry put it
  -- at (+1,-1). It must use the MUD cell and never appear as another teal room.
  { id = 12, ext_id = "302", name = "North road", area = "Town",
    x = 1, y = -1, z = 0, flags = 0,
    exits = {{ dir = "e", to = 13 }} },
  { id = 13, ext_id = "303", name = "North-east shop", area = "Town",
    x = 1, y = -1, z = 0, flags = 0,
    exits = {{ dir = "w", to = 12 }} },
  -- The renderer must reject a different-z room even if a buggy provider
  -- returns it in the same viewport result.
  { id = 14, ext_id = "304", name = "Upper north-west", area = "Town",
    x = -1, y = -1, z = 1, flags = 0, exits = {} },
  -- Always outside the pane; clipping must remain safe.
  { id = 15, ext_id = "305", name = "Far away", area = "Town",
    x = 100, y = 100, z = 0, flags = 0, exits = {} },
  -- Virtual rooms are retained in the store but never belong in the overlay.
  { id = 16, ext_id = "306", name = "Virtual west", area = "Town",
    x = -1, y = 0, z = 0, flags = map.FLAG_VIRTUAL, exits = {} },
  -- A learned shared ID can remain in a foreign row, but must not be overlaid.
  { id = 17, ext_id = "307", name = "Foreign learned west", area = "Town",
    x = -1, y = 0, z = 0, flags = 0, exits = {} },
}

local memory_rooms = {
  [301] = { id = 301, name = "Square", connections = { n = 302 } },
  [302] = { id = 302, name = "North road", connections = { e = 303 } },
  [303] = { id = 303, name = "North-east shop", connections = { w = 302 } },
}
local mapper = {
  current_room = function() return memory_rooms[301] end,
  get_room = function(id) return memory_rooms[id] end,
  get_freshness = function() freshness_calls = freshness_calls + 1; return 1 end,
  list_waypoints = function() return {} end,
  store_available = function() return true end,
  store_version = function() return version end,
  shared_id_rooms = function()
    shared_id_calls = shared_id_calls + 1
    return {307}
  end,
  store_viewport = function(_, _, _)
    query_calls = query_calls + 1
    return { current = store_rooms[1], rooms = store_rooms, truncated = false }
  end,
  render = function() end,
}

local roominfo = {
  room = function() return "" end, area = function() return "Town" end,
  exits_string = function() return "" end,
  monsters = function() return {} end, players = function() return {} end,
  items = function() return {} end,
  is_synced = function() return true end, room_id = function() return 301 end,
}
plugin = { get = function(name)
  return ({ minimap = minimap, mapper = mapper, roominfo = roominfo })[name]
end }

local drawn = {}
ui = {
  box = function() end,
  rect = function(x, y, w, h) return { x = x, y = y, w = w, h = h } end,
  text = function(r, s) drawn[#drawn + 1] = { r = r, s = s } end,
  text_ansi = function(r, s) drawn[#drawn + 1] = { r = r, s = s } end,
}

local command_spec
local real_require = require
require = plugin_require.test_env(nil, {
  command = {
    register = function(spec) command_spec = spec; return 1 end,
    unregister = function() end,
  },
})

local printed = {}
local real_print = print
print = function(...)
  local parts = {}
  for i = 1, select("#", ...) do parts[#parts + 1] = tostring(select(i, ...)) end
  printed[#printed + 1] = table.concat(parts, " ")
end

package.loaded.mapview = nil
local mapview = real_require("mapview")
mapview.on_load()
print = real_print

local function strip(s) return (s:gsub("\027%[[0-9;]*m", "")) end
local function render()
  drawn = {}
  mapview.render({ x = 0, y = 0, w = 11, h = 7 }, { show_border = false })
  table.sort(drawn, function(a, b) return a.r.y < b.r.y end)
  return drawn
end
local function joined_plain(lines)
  local out = {}
  for _, line in ipairs(lines) do out[#out + 1] = strip(line.s) end
  return table.concat(out, "\n")
end
local function joined_raw(lines)
  local out = {}
  for _, line in ipairs(lines) do out[#out + 1] = line.s end
  return table.concat(out, "\n")
end
local function count_fixed(text, needle)
  local count, at = 0, 1
  while true do
    local found = text:find(needle, at, true)
    if not found then return count end
    count, at = count + 1, found + #needle
  end
end

local lines = render()
local plain, raw = joined_plain(lines), joined_raw(lines)
local known_sgr = "\027[38;2;70;130;120m"
local corridor_sgr = "\027[38;2;50;90;85m"
check("known north-east room is added", raw:find(known_sgr .. "O", 1, true) ~= nil, plain)
check("known connecting corridor is added", raw:find(corridor_sgr .. "-", 1, true) ~= nil, plain)
check("mud-shown north room remains", select(2, plain:gsub("O", "")) >= 2, plain)
check("mud-shown displaced room is not duplicated",
  count_fixed(raw, known_sgr .. "O") == 1, plain)
check("virtual room is not overlaid", not plain:find("O @", 1, true), plain)
check("learned shared-id foreign row is not overlaid", not plain:find("O @", 1, true), plain)
check("different z room is not added", count_fixed(raw, known_sgr .. "O") == 1, plain)
local in_bounds = true
for _, line in ipairs(lines) do
  if line.r.x < 0 or line.r.y < 0 or line.r.x + line.r.w > 11 or line.r.y >= 7 then
    in_bounds = false
  end
end
check("overlay stays inside pane bounds", in_bounds, plain)
check("one viewport query on first render", query_calls == 1, query_calls)
check("overlay render colours the grid only once", freshness_calls == 1, freshness_calls)

render()
check("unchanged render uses overlay cache", query_calls == 1, query_calls)
check("unchanged render reuses cached learned ids", shared_id_calls == 1, shared_id_calls)

-- A known room whose target cell already contains an uncorrelated MUD room was
-- not drawn, so it must not provide an endpoint for a teal corridor either.
version = version + 1
grid[1] = "O O  "
store_rooms[#store_rooms + 1] = { id = 19, ext_id = "309", name = "Occupied north-west",
  area = "Town", x = -1, y = -1, z = 0, flags = 0,
  exits = {{ dir = "w", to = 20 }} }
store_rooms[#store_rooms + 1] = { id = 20, ext_id = "310", name = "Known far north-west",
  area = "Town", x = -2, y = -1, z = 0, flags = 0,
  exits = {{ dir = "e", to = 19 }} }
lines = render()
raw = joined_raw(lines)
check("no known corridor ends at a different MUD room",
  count_fixed(raw, corridor_sgr .. "-") == 1, joined_plain(lines))
store_rooms[#store_rooms] = nil
store_rooms[#store_rooms] = nil
grid[1] = "  O  "

version = version + 1
store_rooms[#store_rooms + 1] = { id = 18, ext_id = "8", name = "Tied collision",
  area = "Town", x = 1, y = -1, z = 0, flags = 0, exits = {} }
lines = render()
raw = joined_raw(lines)
check("unresolved collision tie draws no known room",
  raw:find(known_sgr, 1, true) == nil, joined_plain(lines))
store_rooms[#store_rooms] = nil

version = version + 1
store_rooms[#store_rooms + 1] = { id = 16, ext_id = "6", name = "West",
  area = "Town", x = -1, y = 0, z = 0, flags = -4, exits = {} }
lines = render()
raw = joined_raw(lines)
check("mapper write version invalidates overlay cache", query_calls == 4, query_calls)
check("negative flags are treated as not virtual", raw:find(known_sgr, 1, true) ~= nil,
  joined_plain(lines))
store_rooms[#store_rooms] = nil

version = version + 1
store_rooms[#store_rooms + 1] = { id = 16, ext_id = "6", name = "West",
  area = "Town", x = -1, y = 0, z = 0, flags = "invalid", exits = {} }
lines = render()
raw = joined_raw(lines)
check("non-number flags are treated as not virtual", raw:find(known_sgr, 1, true) ~= nil,
  joined_plain(lines))
store_rooms[#store_rooms] = nil

command_spec.handler("known off")
lines = render()
raw = joined_raw(lines)
check("known off removes store overlay", raw:find(known_sgr, 1, true) == nil,
  joined_plain(lines))
check("known off setting is reported", mapview.get_settings().show_known == false)

-- The command uses explicit on/off values and persists with the other settings.
command_spec.handler("known on")
mapview.on_unload()
check("known setting persists", saved and saved.settings and saved.settings.show_known == true)

-- Debug on an older build prints the same single fallback explanation as mapper.
mapper.store_available = function() return false end
printed = {}
print = function(...)
  local parts = {}
  for i = 1, select("#", ...) do parts[#parts + 1] = tostring(select(i, ...)) end
  printed[#printed + 1] = table.concat(parts, " ")
end
command_spec.handler("debug")
print = real_print
local fallback = "map store unavailable (needs a Lera build with the native map module); using legacy mapper.json"
local fallback_count = 0
for _, line in ipairs(printed) do if line:find(fallback, 1, true) then fallback_count = fallback_count + 1 end end
check("mapview debug prints one fallback line", fallback_count == 1, fallback_count)

if failures > 0 then os.exit(1) end
print("ALL PASS")
