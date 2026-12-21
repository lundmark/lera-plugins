-- Mapview Plugin for Lera
-- Hybrid visualization combining minimap (real-time ASCII), mapper compatibility
-- data, and the native map store's known-room overlay.
-- Uses color to show: mapped vs unmapped, known, freshness, mobs, players,
-- waypoints and connecting exits.
-- The known overlay requires lundmark/lera#140's native Map API and disappears
-- cleanly on older builds while the original hybrid view keeps working.

local M = {}
M.name = "mapview"
M.version = "1.0"
M.priority = 70  -- Run after mapper (60), minimap (15), roominfo (10)

--------------------------------------------------------------------------------
-- State
--------------------------------------------------------------------------------

local settings = {
  show_mobs = true,
  show_players = true,
  show_freshness = true,
  show_waypoints = true,
  show_unmapped = true,
  show_known = true,
}

local command_id = nil
local overlay_cache = { key = nil, value = nil, learned_shared_ids = nil }
local native_map_resolution_attempted = false
local cached_virtual_flag = nil
local native_map
local viewport = { dx = 0, dy = 0, floor = 0, area = nil,
  area_id = nil, base_z = nil, cx = nil, cy = nil }
local pointer_targets = {}
local pointer_down = nil
local MAP_STORE_UNAVAILABLE = "map store unavailable (needs a Lera build with "
  .. "the native map module); using legacy mapper.json"

-- Rows the contents list will not take from the map, however crowded the room.
local LINES_RESERVED_FOR_MAP = 3

-- require("command") is optional: a profile that never required 'commands' has
-- no registry, and the map rendering still works.
local command
do
  local ok, mod = pcall(require, "command")
  if ok then command = mod end
end

-- Direction offsets for correlating minimap positions to mapper rooms
-- Minimap uses room-corridor-room pattern (2 units apart)
local direction_offsets = {
  n = {-2, 0}, s = {2, 0}, e = {0, 2}, w = {0, -2},
  ne = {-2, 2}, nw = {-2, -2}, se = {2, 2}, sw = {2, -2},
}

local reverse_dirs = {
  n = "s", s = "n", e = "w", w = "e",
  ne = "sw", nw = "se", se = "nw", sw = "ne",
}

--------------------------------------------------------------------------------
-- Color Definitions (ANSI RGB)
--------------------------------------------------------------------------------

-- Format: {r, g, b} for foreground, {r, g, b} for background, or nil for default

local colors = {
  -- Current room
  current_fg = {255, 255, 255},
  current_bg = {40, 40, 100},

  -- Freshness levels (mapped rooms)
  fresh_fg = {200, 220, 255},     -- < 5 min: light blue-white
  stale_fg = {140, 150, 180},     -- < 1 hr: dim blue-gray
  old_fg = {90, 95, 110},         -- < 24 hr: very dim gray
  ancient_fg = {60, 60, 70},      -- > 24 hr: almost invisible

  -- Unmapped (visible in minimap but not in mapper DB)
  unmapped_fg = {70, 70, 80},     -- dark gray

  -- Known in the persistent store but outside the MUD's visible Room.Map.
  known_fg = {70, 130, 120},      -- muted teal-green
  known_corridor_fg = {50, 90, 85}, -- dimmer matching teal

  -- Mobs (overrides freshness when mobs present). One colour only: a grid cell
  -- carries a single m glyph however many monsters stand there, so the protocol
  -- cannot express a count and there is no tiering to colour.
  mob1_fg = {255, 255, 180},      -- monsters present: pale yellow

  -- Players
  player_fg = {100, 220, 220},    -- cyan tint

  -- Waypoint
  waypoint_bg = {80, 40, 100},    -- purple background
  waypoint_fg = {190, 130, 220},  -- the [Waypoint: x] tag, echoing the grid bg

  -- Room name annotations
  area_fg = {130, 130, 150},      -- the [Area: x] tag: present but secondary

  -- Items (the third contents kind; monsters use mob1_fg, players player_fg)
  item_fg = {200, 170, 120},      -- warm tan

  -- Corridors/connections
  corridor_fg = {100, 100, 120},  -- dim for corridors
  corridor_mapped_fg = {130, 130, 150},

  -- Unknown exits
  unknown_fg = {50, 50, 60},
  special_fg = {230, 160, 90},
  cross_z_fg = {170, 140, 230},
  cross_area_fg = {100, 200, 150},
}

--------------------------------------------------------------------------------
-- ANSI Color Helpers
--------------------------------------------------------------------------------

local function rgb_fg(r, g, b)
  return string.format("\027[38;2;%d;%d;%dm", r, g, b)
end

local function rgb_bg(r, g, b)
  return string.format("\027[48;2;%d;%d;%dm", r, g, b)
end

local function reset()
  return "\027[0m"
end

local function colorize(char, fg, bg)
  local result = ""
  if bg then
    result = result .. rgb_bg(bg[1], bg[2], bg[3])
  end
  if fg then
    result = result .. rgb_fg(fg[1], fg[2], fg[3])
  end
  result = result .. char .. reset()
  return result
end

--------------------------------------------------------------------------------
-- Position Correlation
--------------------------------------------------------------------------------

-- A grid cell is a room position when minimap's legend says so -- minimap
-- owns glyph semantics, so this delegates rather than matching characters
-- itself. Absent minimap (a profile may load mapview without it), fall back
-- to "nothing is a room cell": BFS correlation degrades to finding nothing
-- rather than guessing at a legend it cannot see. The handle is passed in:
-- plugin.get is a C lookup and the caller resolves it once per render instead
-- of once per grid cell.
local function is_room_cell(minimap, char)
  if not (minimap and minimap.is_room_cell) then return false end
  return minimap.is_room_cell(char)
end

-- The room cell at an exact column, or nil.
--
-- There is no positional fuzz any more, and there must not be: Room.Map rows
-- are exactly `w` glyphs, validated per row, and nothing strips leading
-- whitespace, so a room's column is exact. Grid rooms sit two cells apart, so
-- searching even one cell either side would land on the neighbouring room's
-- cell and turn a missing cell into a confidently wrong room association.
local function room_cell_at(minimap, line, col)
  if col < 1 or col > #line then return nil end
  local char = line:sub(col, col)
  if not is_room_cell(minimap, char) then return nil end
  return col, char
end

-- Build a map from minimap grid positions to mapper room IDs
-- Uses BFS from player position following known exits
local function correlate_positions(minimap_lines, player_pos, mapper, current_room_id, minimap)
  if not player_pos or not current_room_id then
    return {}
  end

  local room = mapper.get_room(current_room_id)
  if not room then
    return {}
  end

  -- Map of "row,col" -> room_id
  local position_to_room = {}
  -- Map of room_id -> {row, col}
  local room_to_position = {}

  -- Start with current room at player position
  local key = player_pos.row .. "," .. player_pos.col
  position_to_room[key] = current_room_id
  room_to_position[current_room_id] = {row = player_pos.row, col = player_pos.col}

  -- BFS queue: {room_id, row, col}
  local queue = {{current_room_id, player_pos.row, player_pos.col}}
  local visited = {[current_room_id] = true}

  while #queue > 0 do
    local item = table.remove(queue, 1)
    local rid, row, col = item[1], item[2], item[3]

    local r = mapper.get_room(rid)
    if r and r.connections then
      for dir, target_id in pairs(r.connections) do
        if not visited[target_id] then
          local offset = direction_offsets[dir]
          if offset then
            local new_row = row + offset[1]
            local expected_col = col + offset[2]

            -- Verify row is within map bounds
            if new_row >= 1 and new_row <= #minimap_lines then
              local line = minimap_lines[new_row]
              local found_col = room_cell_at(minimap, line, expected_col)
              if found_col then
                local new_key = new_row .. "," .. found_col
                position_to_room[new_key] = target_id
                room_to_position[target_id] = {row = new_row, col = found_col}
                visited[target_id] = true
                table.insert(queue, {target_id, new_row, found_col})
              end
            end
          end
        end
      end
    end
  end

  return position_to_room, room_to_position
end

--------------------------------------------------------------------------------
-- Get Room Info at Position
--------------------------------------------------------------------------------

-- Returns info about what should be displayed at a minimap position
local function get_position_info(row, col, char, position_to_room, mapper, waypoint_rooms, minimap)
  -- minimap owns glyph semantics: the fixed legend contract makes X a link, and
  -- per-cell counts no longer exist. The handle is passed in so a render
  -- resolves the plugin once instead of once per grid cell.
  local class = (minimap and minimap.glyph_class) and minimap.glyph_class(char) or "other"

  local info = {
    char = char,
    class = class,
    fg = nil,
    bg = nil,
    is_current = false,
    is_mapped = false,
    is_waypoint = false,
    mob_count = 0,
    has_players = false,
    freshness = 0,
  }

  if class == "you" then
    info.is_current = true
    info.is_mapped = true
    info.fg = colors.current_fg
    info.bg = colors.current_bg
    return info
  end

  -- Check if this position correlates to a mapped room
  local key = row .. "," .. col
  local room_id = position_to_room[key]

  if room_id then
    info.is_mapped = true

    -- Check if it's a waypoint
    if settings.show_waypoints and waypoint_rooms and waypoint_rooms[room_id] then
      info.is_waypoint = true
      info.bg = colors.waypoint_bg
    end

    -- Get freshness
    if mapper and mapper.get_freshness then
      info.freshness = mapper.get_freshness(room_id)
    end
  end

  -- Room.Map reports that a room holds monsters, but not how many: the
  -- mudlib collapses counts to a single m glyph, and the current room's own
  -- cell renders as "you" (returned above), never as "monsters" -- so a
  -- per-cell count is never available here. The real count for the room the
  -- player is standing in reaches the pane separately, via the M: info line
  -- built from roominfo.monsters() below.
  if class == "monsters" then
    info.mob_count = 1
    if settings.show_mobs then
      info.fg = colors.mob1_fg
    end
    return info
  end

  if class == "players" then
    info.has_players = true
    if settings.show_players then
      info.fg = colors.player_fg
    end
    return info
  end

  if class == "link" then
    if info.is_mapped then
      info.fg = colors.corridor_mapped_fg
    else
      info.fg = colors.corridor_fg
    end
    return info
  end

  if class == "unknown" then
    info.fg = colors.unknown_fg
    return info
  end

  if class == "room" or class == "enter" or class == "dark"
      or class == "updown" or class == "up" or class == "down" then
    if info.is_mapped and settings.show_freshness then
      -- Color by freshness
      if info.freshness >= 0.7 then
        info.fg = colors.fresh_fg
      elseif info.freshness >= 0.4 then
        info.fg = colors.stale_fg
      elseif info.freshness >= 0.1 then
        info.fg = colors.old_fg
      else
        info.fg = colors.ancient_fg
      end
    elseif not info.is_mapped and settings.show_unmapped then
      -- Unmapped room visible in minimap
      info.fg = colors.unmapped_fg
    end
  end

  return info
end

--------------------------------------------------------------------------------
-- Known-room store overlay
--------------------------------------------------------------------------------

local corridor_glyphs = {
  n = "|", s = "|", e = "-", w = "-",
  ne = "/", sw = "/", nw = "\\", se = "\\",
}

local function cell_key(row, col)
  return row .. "," .. col
end

local function numeric_ext_id(ext_id)
  if type(ext_id) ~= "string" then return nil end
  local id = tonumber(ext_id)
  if not id or id ~= math.floor(id) or tostring(id) ~= ext_id then return nil end
  return id
end

local function resolve_virtual_flag()
  local native = type(rawget(_G, "map")) == "table" and rawget(_G, "map") or nil
  if not native and not native_map_resolution_attempted then
    native_map_resolution_attempted = true
    local ok, mod = pcall(require, "map")
    if ok and type(mod) == "table" then native = mod end
  end
  if native then
    local flag = native.FLAG_VIRTUAL
    cached_virtual_flag = type(flag) == "number" and flag > 0 and flag or 1
  end
  return cached_virtual_flag or 1
end

local function resolve_native_map()
  local candidate = type(rawget(_G, "map")) == "table" and rawget(_G, "map") or nil
  if not candidate and not native_map_resolution_attempted then
    native_map_resolution_attempted = true
    local ok, mod = pcall(require, "map")
    if ok and type(mod) == "table" then candidate = mod end
  end
  native_map = candidate
  return native_map
end

local function stored_current_room(native, current)
  if not native or not current or type(native.room_by_ext) ~= "function"
      or type(native.get_room) ~= "function" then return nil end
  local lookup_ok, store_id = pcall(native.room_by_ext, tostring(current.id))
  if not lookup_ok or not store_id then return nil end
  local get_ok, stored = pcall(native.get_room, store_id)
  if not get_ok then return nil end
  return stored
end

local function has_virtual_flag(flags, flag)
  if type(flags) ~= "number" or flags < 0 then return false end
  return math.floor(flags / flag) % 2 == 1
end

-- Pads the MUD grid around @ to the available pane, then overlays native-store
-- rooms and exits only into blank cells. The source query is cached by the
-- mapper's monotonic write version, current room and viewport size; rebuilding
-- the cheap character grid does not re-query the store.
local function build_known_overlay(minimap_lines, player_pos, position_to_room,
                                   mapper, current_room_id, width, height)
  if not settings.show_known or not player_pos or not current_room_id
      or not mapper or not mapper.store_available or not mapper.store_available()
      or not mapper.store_viewport or not mapper.store_version
      or width <= 0 or height <= 0 then
    return nil
  end

  local raw_width = 0
  for _, line in ipairs(minimap_lines) do
    if #line > raw_width then raw_width = #line end
  end
  local grid_width = math.max(raw_width, width)
  local grid_height = math.max(#minimap_lines, height)
  local center_row = math.floor((grid_height + 1) / 2)
  local center_col = math.floor((grid_width + 1) / 2)
  local top = math.max(0, center_row - player_pos.row)
  local left = math.max(0, center_col - player_pos.col)
  if top + #minimap_lines > grid_height then grid_height = top + #minimap_lines end
  if left + raw_width > grid_width then grid_width = left + raw_width end

  local grid = {}
  for row = 1, grid_height do
    grid[row] = {}
    for col = 1, grid_width do grid[row][col] = " " end
  end
  for raw_row, line in ipairs(minimap_lines) do
    for raw_col = 1, #line do
      grid[raw_row + top][raw_col + left] = line:sub(raw_col, raw_col)
    end
  end

  local shifted_positions = {}
  local shown_room_ids = {[current_room_id] = true}
  local shown_cells = {}
  for key, room_id in pairs(position_to_room or {}) do
    local raw_row, raw_col = key:match("^(%d+),(%d+)$")
    if raw_row then
      local shifted_key = cell_key(tonumber(raw_row) + top, tonumber(raw_col) + left)
      shifted_positions[shifted_key] = room_id
      shown_room_ids[room_id] = true
      shown_cells[room_id] = shifted_key
    end
  end

  local version = mapper.store_version()
  local cache_key = table.concat({tostring(current_room_id), tostring(version),
    tostring(grid_width), tostring(grid_height)}, ":")
  local cache_hit = overlay_cache.key == cache_key
  local viewport = cache_hit and overlay_cache.value or nil
  local learned_shared_ids = cache_hit and overlay_cache.learned_shared_ids or nil
  if not cache_hit then
    local half_x = math.floor((grid_width + 1) / 4) + 1
    local half_y = math.floor((grid_height + 1) / 4) + 1
    viewport = mapper.store_viewport(current_room_id, half_x, half_y)
    learned_shared_ids = {}
    if mapper.shared_id_rooms then
      for _, ext_id in ipairs(mapper.shared_id_rooms()) do
        learned_shared_ids[ext_id] = true
      end
    end
    overlay_cache.key, overlay_cache.value = cache_key, viewport or false
    overlay_cache.learned_shared_ids = learned_shared_ids
  end
  if viewport == false then viewport = nil end
  if not viewport or not viewport.current then return nil end

  local current = viewport.current
  if current.x == nil or current.y == nil or current.z == nil then return nil end
  -- Resolve the native flag once per overlay build, never once per room.
  local virtual_flag = resolve_virtual_flag()
  local player_row, player_col = player_pos.row + top, player_pos.col + left
  local candidates = {}
  local shown_store_rooms, shown_store_positions = {}, {}
  for _, room in ipairs(viewport.rooms or {}) do
    -- store_viewport filters to the current z. Keep this guard so a bad
    -- provider or stale test double can never leak another floor into the pane.
    local ext_id = numeric_ext_id(room.ext_id)
    local visible = not has_virtual_flag(room.flags, virtual_flag)
      and not (ext_id and learned_shared_ids[ext_id])
    if visible and ext_id and shown_room_ids[ext_id] then
      local key = shown_cells[ext_id]
      if key then
        local row, col = key:match("^(%d+),(%d+)$")
        shown_store_rooms[room.id] = room
        shown_store_positions[room.id] = { row = tonumber(row), col = tonumber(col) }
      end
    elseif visible
        and room.x ~= nil and room.y ~= nil and room.z == current.z then
      local row = player_row + (room.y - current.y) * 2
      local col = player_col + (room.x - current.x) * 2
      if row >= 1 and row <= grid_height and col >= 1 and col <= grid_width then
        local key = cell_key(row, col)
        if candidates[key] == nil then
          candidates[key] = room
        else
          -- Query rooms have no freshness field. More than one room at a cell
          -- has no honest winner, so leave that cell unresolved.
          candidates[key] = false
        end
      end
    end
  end

  local overlay_cells = {}
  local selected, positions, overlaid_rooms = {}, {}, {}
  for id, room in pairs(shown_store_rooms) do
    selected[id] = room
    positions[id] = shown_store_positions[id]
  end
  for key, room in pairs(candidates) do
    if room then
      local row, col = key:match("^(%d+),(%d+)$")
      row, col = tonumber(row), tonumber(col)
      if grid[row][col] == " " then
        selected[room.id] = room
        positions[room.id] = { row = row, col = col }
        grid[row][col] = "O"
        overlay_cells[key] = "room"
        overlaid_rooms[room.id] = true
      end
    end
  end

  -- Draw a corridor only for a spatially matching resolved edge with at least
  -- one overlaid endpoint. This covers known-known and shown-known links without
  -- inventing geometry for unresolved/custom exits.
  for id, room in pairs(selected) do
    local source = positions[id]
    for _, exit in ipairs(room.exits or {}) do
      local offset = direction_offsets[exit.dir]
      local target = exit.to and positions[exit.to] or nil
      if offset and target
          and target.row == source.row + offset[1]
          and target.col == source.col + offset[2]
          and (overlaid_rooms[id] or overlaid_rooms[exit.to]) then
        local row = source.row + math.floor(offset[1] / 2)
        local col = source.col + math.floor(offset[2] / 2)
        if grid[row][col] == " " then
          grid[row][col] = corridor_glyphs[exit.dir]
          overlay_cells[cell_key(row, col)] = "corridor"
        end
      end
    end
  end

  local lines = {}
  for row = 1, grid_height do lines[row] = table.concat(grid[row]) end
  return {
    lines = lines,
    overlay_cells = overlay_cells,
    position_to_room = shifted_positions,
  }
end

--------------------------------------------------------------------------------
-- Native map.view viewport
--------------------------------------------------------------------------------

local view_offsets = {
  n = {0, -1}, s = {0, 1}, e = {1, 0}, w = {-1, 0},
  ne = {1, -1}, nw = {-1, -1}, se = {1, 1}, sw = {-1, 1},
}

local view_corridors = {
  n = "|", s = "|", e = "-", w = "-",
  ne = "/", sw = "/", nw = "\\", se = "\\",
}

local function room_external_id(room)
  return numeric_ext_id(room and room.ext_id)
end

local function fallback_view(native, area, z, cx, cy, width, height)
  if type(native.rooms_in_box) ~= "function" then return nil end
  local x1 = cx - math.floor((width - 1) / 2)
  local y1 = cy - math.floor((height - 1) / 2)
  local x2, y2 = x1 + width - 1, y1 + height - 1
  local boxed, err = native.rooms_in_box(area, x1, y1, z, x2, y2, z,
    { max_rooms = 2000 })
  if not boxed then return nil, err end
  local included, exits = {}, {}
  for _, room in ipairs(boxed.rooms or {}) do included[room.id] = true end
  for _, room in ipairs(boxed.rooms or {}) do
    for _, exit in ipairs(room.exits or {}) do
      local destination = exit.to and type(native.get_room) == "function"
        and native.get_room(exit.to) or nil
      exits[#exits + 1] = {
        from_id = room.id, to_id = exit.to, dir = exit.dir,
        command = exit.command, weight = exit.weight or 1,
        locked = exit.locked or false, door = exit.door or 0,
        in_view = exit.to and included[exit.to] or false,
        cross_z = destination and destination.z ~= nil and destination.z ~= z or false,
        cross_area = destination and destination.area ~= nil
          and destination.area ~= area or false,
        to_x = destination and destination.x or nil,
        to_y = destination and destination.y or nil,
        to_z = destination and destination.z or nil,
      }
    end
  end
  return { area = area, z = z, bounds = { x1 = x1, y1 = y1, x2 = x2, y2 = y2 },
    rooms = boxed.rooms or {}, exits = exits, truncated = boxed.truncated }
end

local function query_native_view(mapper, width, height)
  local native = resolve_native_map()
  if not native or (type(native.view) ~= "function"
      and type(native.rooms_in_box) ~= "function") then return nil end
  local current = mapper and mapper.current_room and mapper.current_room() or nil
  local stored
  if current and type(native.room_by_ext) == "function"
      and type(native.get_room) == "function" then
    local id_ok, store_id = pcall(native.room_by_ext, tostring(current.id))
    if id_ok and store_id then
      local get_ok, result = pcall(native.get_room, store_id)
      if get_ok then stored = result end
    end
  end
  if not viewport.area and (not stored or not stored.area or stored.x == nil
      or stored.y == nil or stored.z == nil) then return nil end
  local cells_w = math.max(1, math.floor((width + 1) / 2))
  local cells_h = math.max(1, math.floor((height + 1) / 2))
  local area = viewport.area or stored.area
  local anchor_x = viewport.area and viewport.cx or stored.x
  local anchor_y = viewport.area and viewport.cy or stored.y
  local anchor_z = viewport.area and viewport.base_z or stored.z
  local cx, cy = anchor_x + viewport.dx, anchor_y + viewport.dy
  local z = anchor_z + viewport.floor
  local ok, result, err
  if type(native.view) == "function" then
    ok, result, err = pcall(native.view, area, z, cx, cy,
      cells_w, cells_h, { max_rooms = 2000 })
  else
    ok, result, err = pcall(fallback_view, native, area, z, cx, cy,
      cells_w, cells_h)
  end
  if not ok or not result then return nil, ok and err or result end
  return result, stored, current and current.id or nil
end

local function build_native_view(mapper, width, height)
  if width <= 0 or height <= 0 then return nil end
  local ok, result, current_store, current_ext = pcall(query_native_view,
    mapper, width, height)
  if not ok then return nil end
  if not result or not result.bounds then return nil end
  local grid, kinds = {}, {}
  for row = 1, height do
    grid[row], kinds[row] = {}, {}
    for col = 1, width do grid[row][col] = " " end
  end
  local positions, rooms_by_id, room_cells = {}, {}, {}
  local candidates = {}
  for _, room in ipairs(result.rooms or {}) do
    if room.x ~= nil and room.y ~= nil and room.z == result.z then
      local row = (room.y - result.bounds.y1) * 2 + 1
      local col = (room.x - result.bounds.x1) * 2 + 1
      if row >= 1 and row <= height and col >= 1 and col <= width then
        local key = cell_key(row, col)
        local old = candidates[key]
        if not old or room.id < old.id then candidates[key] = room end
      end
    end
  end
  for key, room in pairs(candidates) do
    local row, col = key:match("^(%d+),(%d+)$")
    row, col = tonumber(row), tonumber(col)
    local ext_id = room_external_id(room)
    local current = current_store and room.id == current_store.id
      or current_ext ~= nil and ext_id == current_ext
    grid[row][col] = current and "@" or "O"
    kinds[row][col] = current and "current" or "room"
    positions[room.id] = { row = row, col = col }
    rooms_by_id[room.id] = room
    if ext_id then room_cells[key] = ext_id end
  end

  local function marker(source, char, kind, preferred)
    local choices = {}
    if preferred then choices[#choices + 1] = preferred end
    choices[#choices + 1] = {1, 0}
    choices[#choices + 1] = {-1, 0}
    choices[#choices + 1] = {0, 1}
    choices[#choices + 1] = {0, -1}
    for _, offset in ipairs(choices) do
      local row, col = source.row + offset[2], source.col + offset[1]
      if row >= 1 and row <= height and col >= 1 and col <= width
          and grid[row][col] == " " then
        grid[row][col], kinds[row][col] = char, kind
        return
      end
    end
  end

  for _, exit in ipairs(result.exits or {}) do
    local source = positions[exit.from_id]
    if source then
      local offset = view_offsets[exit.dir]
      local destination = exit.to_id and positions[exit.to_id] or nil
      local special = not offset and exit.dir ~= "u" and exit.dir ~= "d"
        and exit.dir ~= "up" and exit.dir ~= "down"
      if exit.cross_area then
        marker(source, "A", "cross_area", offset)
      elseif exit.cross_z or exit.dir == "u" or exit.dir == "up"
          or exit.dir == "d" or exit.dir == "down" then
        local up = exit.to_z ~= nil and exit.to_z > result.z
          or exit.dir == "u" or exit.dir == "up"
        marker(source, up and "^" or "v", "cross_z", offset)
      elseif special or (type(exit.command) == "string" and exit.command ~= ""
          and exit.command ~= exit.dir) then
        marker(source, "!", "special", offset)
      elseif offset and destination
          and destination.row == source.row + offset[2] * 2
          and destination.col == source.col + offset[1] * 2 then
        local row, col = source.row + offset[2], source.col + offset[1]
        if row >= 1 and row <= height and col >= 1 and col <= width
            and grid[row][col] == " " then
          grid[row][col], kinds[row][col] = view_corridors[exit.dir], "corridor"
        end
      elseif offset then
        marker(source, view_corridors[exit.dir], "corridor", offset)
      end
    end
  end
  local lines = {}
  for row = 1, height do lines[row] = table.concat(grid[row]) end
  return { lines = lines, kinds = kinds, room_cells = room_cells,
    current_ext = current_ext, result = result }
end

--------------------------------------------------------------------------------
-- Rendering
--------------------------------------------------------------------------------

function M.render(rect, opts)
  opts = opts or {}
  local local_pass = not (lera and type(lera.render_pass) == "function"
    and lera.render_pass() == "remote")
  if local_pass then pointer_targets = {} end
  local show_border = opts.show_border ~= false
  local title = opts.title or "Map"

  local rx, ry, rw, rh
  if type(rect.x) == "function" then
    rx, ry, rw, rh = rect:x(), rect:y(), rect:w(), rect:h()
  else
    rx, ry, rw, rh = rect.x, rect.y, rect.w, rect.h
  end
  local pane_x, pane_y = rx, ry

  if show_border then
    ui.box(rect, "single", title)
    rx, ry, rw, rh = rx + 1, ry + 1, rw - 2, rh - 2
  end

  if rw <= 0 or rh <= 0 then return end

  -- Get plugin references
  local minimap = plugin.get("minimap")
  local mapper = plugin.get("mapper")
  local roominfo = plugin.get("roominfo")
  local view_map = resolve_native_map()
  local native_view_available = view_map and (type(view_map.view) == "function"
    or type(view_map.rooms_in_box) == "function")

  local next_text = minimap and minimap.next_steps_text and minimap.next_steps_text()

  -- Keep the preview available even before a Room.Map packet arrives.
  if (not minimap or not minimap.has_map()) and not native_view_available then
    local map_height = rh - (next_text and 1 or 0)
    if mapper then
      if next_text then
        if map_height > 0 then
          mapper.render(ui.rect(rx, ry, rw, map_height), {show_border = false})
        end
      else
        mapper.render(rect, opts)
      end
    elseif map_height > 0 then
      ui.text(ui.rect(rx, ry, rw, 1), ("No map data"):sub(1, rw))
    end
    if next_text then
      if #next_text > rw then next_text = next_text:sub(1, rw - 1) .. "~" end
      ui.text(ui.rect(rx, ry + rh - 1, rw, 1), next_text)
    end
    return
  end

  -- Get minimap data
  local minimap_lines = minimap and minimap.has_map() and minimap.get_map_lines() or {}
  if #minimap_lines == 0 and not native_view_available then
    ui.text(ui.rect(rx, ry, rw, 1), "No minimap")
    return
  end

  local player_pos = minimap and minimap.has_map() and minimap.get_player_position() or nil
  local current_room_id = mapper and mapper.current_room() and mapper.current_room().id

  -- roominfo is the sole GMCP Room.* subscriber and mapper seeds itself from
  -- roominfo's current state at load, so the two room ids agree: there is no
  -- longer even a hot-reload window where mapper trails behind. The guards that
  -- tolerated two independently timed sources are gone with the sources, and so
  -- is /mapview debug's divergence warning.
  local position_to_room = {}
  local waypoint_rooms = {}
  if mapper then
    position_to_room = correlate_positions(minimap_lines, player_pos, mapper,
                                          current_room_id, minimap)
    local waypoints = mapper.list_waypoints()
    for _, wp in ipairs(waypoints) do
      waypoint_rooms[wp.room_id] = wp.name
    end
  end

  -- Retain the plain base lines until the overlay decision is known. Colouring
  -- them now would be wasted whenever the overlay replaces the grid below.
  local base_lines = {}
  local max_width = 0

  for _, raw_line in ipairs(minimap_lines) do
    local stripped = raw_line:match("^(.-)%s*$") or raw_line
    if #stripped > max_width then
      max_width = #stripped
    end
    base_lines[#base_lines + 1] = stripped
  end

  -- Build info lines first (so we know how much space they need)
  local info_lines = {}
  local speedwalk = plugin.get("speedwalk")

  -- Truncate against the pane width on the plain text, before any colour is
  -- added: an SGR escape costs bytes but no cells, so measuring the coloured
  -- string would clip visible text that actually fits.
  local function fit(text)
    if #text > rw then return text:sub(1, rw - 1) .. "~" end
    return text
  end

  local function add_line(text, fg)
    text = fit(text)
    if text == "" then return end
    info_lines[#info_lines + 1] = fg and colorize(text, fg, nil) or text
  end

  if viewport.area then
    add_line("[View: " .. viewport.area .. " z="
      .. tostring((viewport.base_z or 0) + viewport.floor) .. "]", colors.area_fg)
  end

  -- Room name, annotated with facts about the room the player is standing in.
  -- The annotations ride on the name line rather than taking lines of their
  -- own, and spill onto a continuation line only when the pane is too narrow.
  local room_name = nil
  if roominfo then
    room_name = roominfo.room()
  end
  if (not room_name or room_name == "") and minimap then
    room_name = minimap.room_name()
  end
  room_name = room_name and room_name:match("^%s*(.-)%s*$") or ""

  if room_name ~= "" then
    local segments = { { text = room_name } }

    -- The waypoint tag is mapper's, keyed by room id, so it is true of THIS
    -- room. speedwalk's current_place is deliberately not used here: it only
    -- moves when a walk completes or /speedwalk place is run, and it persists
    -- in the store, so it would label every room with wherever the last walk
    -- ended -- including across sessions, in a profile with no speedwalks.
    local wp_name = current_room_id and waypoint_rooms[current_room_id]
    if wp_name then
      segments[#segments + 1] = {
        text = "[Waypoint: " .. wp_name .. "]",
        fg = colors.waypoint_fg,
      }
    end

    local area = roominfo and roominfo.area()
    if not area or area == "" then area = "Unknown" end
    segments[#segments + 1] = { text = "[Area: " .. area .. "]", fg = colors.area_fg }

    local line, plain = "", ""
    local function flush()
      if plain ~= "" then info_lines[#info_lines + 1] = line end
      line, plain = "", ""
    end
    for _, seg in ipairs(segments) do
      local text = fit(seg.text)
      local sep = (plain == "") and "" or " "
      if plain ~= "" and #plain + #sep + #text > rw then
        flush()
        sep = ""
      end
      plain = plain .. sep .. text
      line = line .. sep .. (seg.fg and colorize(text, seg.fg, nil) or text)
    end
    flush()
  end

  -- Exits (from roominfo)
  if roominfo then
    local exits_str = roominfo.exits_string()
    if exits_str and exits_str ~= "" then
      add_line(exits_str)
    end
  end

  -- Speedwalk place and step counter, but only while a walk is actually
  -- running. See the note above: an idle session has a stale current_place,
  -- and rendering it unconditionally is what put a permanent "home" under
  -- every room name.
  if speedwalk then
    local step_info = speedwalk.step_info()
    local total = step_info and tonumber(step_info.total) or 0
    local place = (total > 0) and speedwalk.get_current_place() or nil
    if place then
      add_line(place .. string.format(" [%d/%d]", step_info.current, total))

      -- Targets
      local targets = speedwalk.get_targets()
      if #targets == 0 then
        local place_config = speedwalk.get_place_config(place)
        if place_config and place_config.targets and place_config.targets ~= "" then
          for target in place_config.targets:gmatch("[^,]+") do
            target = target:match("^%s*(.-)%s*$")
            if target ~= "" then
              table.insert(targets, target)
            end
          end
        end
      end
      if #targets > 0 then
        add_line("T:" .. table.concat(targets, ","))
      end
    end
  end

  if next_text then add_line(next_text) end

  -- Room contents from roominfo, one line per occupant: names are sentences on
  -- this mud and a comma-joined run of them is unreadable. The colour IS the
  -- type marker -- monsters, players and items each take the colour their glyph
  -- gets on the grid above -- so the lines carry no M:/P:/I: prefix and spend
  -- every cell of a narrow pane on the name.
  local contents = {}
  if roominfo then
    for _, name in ipairs(roominfo.monsters()) do
      contents[#contents + 1] = { text = name, fg = colors.mob1_fg }
    end

    for _, name in ipairs(roominfo.players()) do
      contents[#contents + 1] = { text = name, fg = colors.player_fg }
    end

    -- items() is newer than the rest of the roominfo surface; tolerate a
    -- roominfo that predates it rather than erroring the whole pane. Unlike
    -- monsters()/players() it returns entries rather than name strings, since
    -- the mudlib stacks duplicates into a count.
    local items = roominfo.items and roominfo.items() or {}
    for _, e in ipairs(items) do
      local n = tostring(e.name)
      local count = tonumber(e.count) or 1
      if count > 1 then n = n .. " x" .. count end
      contents[#contents + 1] = { text = n, fg = colors.item_fg }
    end
  end

  -- One line per occupant is unbounded, and this is still the map pane: a busy
  -- room would otherwise consume the whole height and push the grid off the
  -- top. Contents get whatever is left after the fixed lines, minus a few rows
  -- kept for the map, and the remainder collapses into a "+N more" marker.
  if #contents > 0 then
    local reserved = math.min(#base_lines, LINES_RESERVED_FOR_MAP)
    local budget = rh - #info_lines - reserved
    if budget >= 1 then
      local shown = #contents
      if shown > budget then
        -- The last available line states what did not fit, so a truncated
        -- list never looks like a complete one.
        shown = budget - 1
      end
      for i = 1, shown do
        add_line(contents[i].text, contents[i].fg)
      end
      if shown < #contents then
        add_line("+" .. (#contents - shown) .. " more", colors.area_fg)
      end
    end
  end

  -- Calculate layout: info at bottom, map centered in remaining space. The
  -- clamp matters: without it a pane shorter than the info block gives a
  -- negative map area and an info_y above ry, drawing over whatever sits
  -- above this pane.
  local info_height = math.min(#info_lines, rh)
  local map_area_height = rh - info_height

  local native_view = native_view_available
    and build_native_view(mapper, rw, map_area_height) or nil
  if not native_view and #minimap_lines == 0 then
    if mapper then mapper.render(rect, opts)
    elseif map_area_height > 0 then ui.text(ui.rect(rx, ry, rw, 1), "No map data") end
    return
  end
  local overlay = not native_view and build_known_overlay(minimap_lines, player_pos,
    position_to_room, mapper, current_room_id, rw, map_area_height) or nil
  local grid_lines = native_view and native_view.lines
    or overlay and overlay.lines or base_lines
  local grid_positions = overlay and overlay.position_to_room or position_to_room
  local output_lines = {}
  max_width = 0
  for row_idx, line in ipairs(grid_lines) do
    if #line > max_width then max_width = #line end
    local colored_line = ""
    for col_idx = 1, #line do
      local char = line:sub(col_idx, col_idx)
      local kind = native_view and native_view.kinds[row_idx]
        and native_view.kinds[row_idx][col_idx]
        or overlay and overlay.overlay_cells[cell_key(row_idx, col_idx)] or nil
      if kind == "current" then
        colored_line = colored_line .. colorize(char, colors.current_fg, colors.current_bg)
      elseif kind == "room" then
        colored_line = colored_line .. colorize(char, colors.known_fg, nil)
      elseif kind == "corridor" then
        colored_line = colored_line .. colorize(char, colors.known_corridor_fg, nil)
      elseif kind == "special" then
        colored_line = colored_line .. colorize(char, colors.special_fg, nil)
      elseif kind == "cross_z" then
        colored_line = colored_line .. colorize(char, colors.cross_z_fg, nil)
      elseif kind == "cross_area" then
        colored_line = colored_line .. colorize(char, colors.cross_area_fg, nil)
      elseif char == " " then
        colored_line = colored_line .. " "
      else
        local info = get_position_info(row_idx, col_idx, char,
          grid_positions, mapper, waypoint_rooms, minimap)
        if info.fg or info.bg then
          colored_line = colored_line .. colorize(info.char, info.fg, info.bg)
        else
          colored_line = colored_line .. char
        end
      end
    end
    output_lines[#output_lines + 1] = colored_line
  end

  local map_height = #output_lines
  local y_offset = math.max(0, math.floor((map_area_height - map_height) / 2))
  local x_offset = math.max(0, math.floor((rw - max_width) / 2))

  if native_view and local_pass then
    for key, room_id in pairs(native_view.room_cells) do
      local row, col = key:match("^(%d+),(%d+)$")
      pointer_targets[cell_key(ry + y_offset + tonumber(row) - 1 - pane_y,
        rx + x_offset + tonumber(col) - 1 - pane_x)] = room_id
    end
  end

  -- Render map (centered in map area)
  for i, line in ipairs(output_lines) do
    local y = ry + y_offset + i - 1
    if y < ry + map_area_height then
      ui.text_ansi(ui.rect(rx + x_offset, y, rw - x_offset, 1), line)
    end
  end

  -- Render info at fixed bottom position
  local info_y = ry + rh - info_height
  for i = 1, info_height do
    -- text_ansi, not text: the contents lines and the name-line tags carry SGR.
    ui.text_ansi(ui.rect(rx, info_y + i - 1, rw, 1), info_lines[i])
  end
end

--------------------------------------------------------------------------------
-- Commands
--------------------------------------------------------------------------------

local function handle_command(args)
  local cmd = args[1] or "help"

  if cmd == "mobs" then
    settings.show_mobs = not settings.show_mobs
    print("[mapview] Mob colors: " .. (settings.show_mobs and "ON" or "OFF"))

  elseif cmd == "players" then
    settings.show_players = not settings.show_players
    print("[mapview] Player colors: " .. (settings.show_players and "ON" or "OFF"))

  elseif cmd == "freshness" then
    settings.show_freshness = not settings.show_freshness
    print("[mapview] Freshness colors: " .. (settings.show_freshness and "ON" or "OFF"))

  elseif cmd == "waypoints" then
    settings.show_waypoints = not settings.show_waypoints
    print("[mapview] Waypoint colors: " .. (settings.show_waypoints and "ON" or "OFF"))

  elseif cmd == "unmapped" then
    settings.show_unmapped = not settings.show_unmapped
    print("[mapview] Unmapped room colors: " .. (settings.show_unmapped and "ON" or "OFF"))

  elseif cmd == "known" then
    local value = args[2]
    if value ~= "on" and value ~= "off" then
      print("[mapview] Usage: /mapview known on|off")
      return
    end
    settings.show_known = value == "on"
    print("[mapview] Known-room overlay: " .. (settings.show_known and "ON" or "OFF"))

  elseif cmd == "pan" then
    local dx, dy = tonumber(args[2]), tonumber(args[3])
    if not dx or not dy or dx ~= math.floor(dx) or dy ~= math.floor(dy) then
      print("[mapview] Usage: /mapview pan <dx> <dy>")
      return
    end
    M.pan(dx, dy)
    print("[mapview] View panned to " .. viewport.dx .. "," .. viewport.dy)

  elseif cmd == "areas" then
    local areas = M.areas()
    if #areas == 0 then print("[mapview] No map areas") else
      print("[mapview] Areas:")
      for _, area in ipairs(areas) do
        print(string.format("  %s (id=%s): %d rooms, %d placed", area.name,
          tostring(area.id or "-"), area.rooms or 0, area.placed or 0))
      end
    end

  elseif cmd == "area" then
    if not args[2] then print("[mapview] Usage: /mapview area <name|id|here>")
    else
      local ok, area_or_err = M.set_area(table.concat(args, " ", 2))
      if ok then
        local state = M.viewport_state()
        print("[mapview] Viewing " .. (state.area or "current area")
          .. (state.z ~= nil and (" at z=" .. state.z) or ""))
      else print("[mapview] Could not switch area: " .. tostring(area_or_err)) end
    end

  elseif cmd == "floors" then
    local state = M.viewport_state()
    local mapper = plugin.get("mapper")
    local current = mapper and mapper.current_room and mapper.current_room()
    local area = state.area or (current and current.area)
    local levels = area and M.z_levels(area) or {}
    if #levels == 0 then print("[mapview] No placed floors") else
      print("[mapview] Floors in " .. tostring(area) .. ":")
      for _, level in ipairs(levels) do
        print(string.format("  z=%d: %d rooms (%d,%d to %d,%d)", level.z,
          level.rooms, level.x1, level.y1, level.x2, level.y2))
      end
    end

  elseif cmd == "floor" then
    local value = args[2]
    local ok, err
    if value == "up" or value == "+" then ok, err = M.change_floor(1)
    elseif value == "down" or value == "-" then ok, err = M.change_floor(-1)
    elseif value == "here" then
      local native, mapper = resolve_native_map(), plugin.get("mapper")
      local current = mapper and mapper.current_room and mapper.current_room()
      local stored = stored_current_room(native, current)
      if stored and (stored.x == nil or stored.y == nil or stored.z == nil) then
        err = "current room is unplaced"
      elseif stored then
        ok, err = M.set_floor(stored.z)
      else
        err = "current floor unavailable"
      end
    else ok, err = M.set_floor(value) end
    if not ok then
      print("[mapview] Usage: /mapview floor <z|up|down|here>"
        .. (err and " (" .. tostring(err) .. ")" or ""))
      return
    end
    local state = M.viewport_state()
    print("[mapview] Floor: " .. tostring(state.z or ("offset " .. viewport.floor)))

  elseif cmd == "recenter" then
    M.recenter()
    print("[mapview] View recentered")

  elseif cmd == "status" or cmd == "debug" then
    local minimap = plugin.get("minimap")
    local mapper = plugin.get("mapper")
    local roominfo = plugin.get("roominfo")
    print("[mapview] Settings:")
    print("  Mob colors: " .. (settings.show_mobs and "ON" or "OFF"))
    print("  Player colors: " .. (settings.show_players and "ON" or "OFF"))
    print("  Freshness colors: " .. (settings.show_freshness and "ON" or "OFF"))
    print("  Waypoint colors: " .. (settings.show_waypoints and "ON" or "OFF"))
    print("  Unmapped colors: " .. (settings.show_unmapped and "ON" or "OFF"))
    print("  Known-room overlay: " .. (settings.show_known and "ON" or "OFF"))
    print("  Pan: " .. viewport.dx .. "," .. viewport.dy)
    print("  Floor offset: " .. viewport.floor)
    local active_area, active_z = viewport.area,
      viewport.base_z and viewport.base_z + viewport.floor or nil
    if not active_area then
      local native = resolve_native_map()
      local current = mapper and mapper.current_room and mapper.current_room()
      local stored = stored_current_room(native, current)
      active_area = stored and stored.area or (current and current.area) or "current"
      active_z = stored and stored.z and stored.z + viewport.floor or nil
    end
    print("  Active area: " .. tostring(active_area))
    print("  Active z: " .. tostring(active_z or "unknown"))

    print("  Minimap: " .. (minimap and minimap.has_map() and "available" or "unavailable"))
    print("  Mapper: " .. (mapper and "available" or "unavailable"))

    if cmd == "debug" and (not mapper or not mapper.store_available
        or not mapper.store_available()) then
      print("  " .. MAP_STORE_UNAVAILABLE)
    end

    -- Debug info for correlation
    if cmd == "debug" then
      -- Roominfo sync state
      if roominfo then
        -- tostring, not `or "N/A"`: false is the normal pre-connection answer.
        local is_synced = roominfo.is_synced and tostring(roominfo.is_synced()) or "N/A"
        local ri_room_id = roominfo.room_id and roominfo.room_id() or nil
        print("  Roominfo synced: " .. tostring(is_synced))
        print("  Roominfo room_id: " .. tostring(ri_room_id))
        if roominfo.debug_state then
          local state = roominfo.debug_state()
          print("  Roominfo has_map: " .. tostring(state.has_map))
        end
      end

      if minimap and minimap.has_map() then
        local player_pos = minimap.get_player_position()
        print("  Player pos: " .. (player_pos and (player_pos.row .. "," .. player_pos.col) or "nil"))
      end
      if mapper then
        local current = mapper.current_room()
        if current then
          print("  Mapper room_id: " .. current.id .. " (" .. current.name .. ")")
          local conn_count = 0
          local conn_dirs = {}
          for dir, _ in pairs(current.connections or {}) do
            conn_count = conn_count + 1
            table.insert(conn_dirs, dir)
          end
          print("  Connections: " .. conn_count .. " (" .. table.concat(conn_dirs, ", ") .. ")")
          local freshness = mapper.get_freshness(current.id)
          print("  Freshness: " .. string.format("%.2f", freshness))
        else
          print("  Mapper room: nil")
        end

        -- Test correlation
        if minimap and minimap.has_map() then
          local minimap_lines = minimap.get_map_lines()
          local player_pos = minimap.get_player_position()
          local current_room_id = current and current.id
          local position_to_room = correlate_positions(minimap_lines, player_pos, mapper,
                                                      current_room_id, minimap)
          local corr_count = 0
          for _ in pairs(position_to_room) do corr_count = corr_count + 1 end
          print("  Correlated positions: " .. corr_count)
        end
      end
    end

  else
    print("[mapview] Hybrid minimap/mapper visualization")
    print("")
    print("Color meanings:")
    print("  Bright white on blue - current room")
    print("  Light blue-white - recently visited (< 5 min)")
    print("  Dim blue-gray - visited within the hour")
    print("  Very dim gray - old room (< 24 hr)")
    print("  Dark gray - unmapped (visible but not explored)")
    print("  Muted teal - known in the map store but outside the MUD map")
    print("  Dim teal - connecting exits for known rooms")
    print("  Pale yellow - rooms with monsters")
    print("  Purple background - waypoint")
    print("")
    print("Info lines under the map (the colour is the only type marker):")
    print("  Pale yellow - monsters in the room")
    print("  Cyan - players in the room")
    print("  Warm tan - items in the room")
    print("  Purple - [Waypoint: name], when this room is a mapper waypoint")
    print("  Dim gray - [Area: name]")
    print("")
    print("Commands:")
    print("  /mapview mobs      - Toggle mob coloring")
    print("  /mapview players   - Toggle player coloring")
    print("  /mapview freshness - Toggle freshness coloring")
    print("  /mapview waypoints - Toggle waypoint highlighting")
    print("  /mapview unmapped  - Toggle unmapped room coloring")
    print("  /mapview known on|off - Show or hide stored rooms beyond the MUD map")
    print("  /mapview pan <dx> <dy> - Pan the stored-map viewport")
    print("  /mapview areas     - List map areas and placed room counts")
    print("  /mapview area <name|id|here> - Browse an area or return here")
    print("  /mapview floors    - List z-level bounds for the active area")
    print("  /mapview floor <z|up|down|here> - Switch the displayed floor")
    print("  /mapview recenter  - Return to the current room and floor")
    print("  /mapview status    - Show current settings")
  end
end

--------------------------------------------------------------------------------
-- Plugin Hooks
--------------------------------------------------------------------------------

function M.on_load()
  native_map_resolution_attempted = false
  cached_virtual_flag = nil
  native_map = nil
  viewport = { dx = 0, dy = 0, floor = 0, area = nil,
    area_id = nil, base_z = nil, cx = nil, cy = nil }
  pointer_targets = {}
  pointer_down = nil
  -- Load settings
  store.load()
  local data = store.get()
  if data and data.settings then
    for k, v in pairs(data.settings) do
      settings[k] = v
    end
  end

  if command then
    local id, err = command.register({
      name = "/mapview",
      usage = "/mapview [mobs|players|freshness|waypoints|unmapped|known on|off|pan|"
        .. "areas|area <name|id|here>|floors|floor <z|up|down|here>|recenter|status]",
      summary = "Hybrid minimap/mapper visualization",
      description = "Draws the MUD's own minimap with mapper data overlaid: "
        .. "mob and player coloring, room freshness, waypoint highlighting and "
        .. "unmapped rooms, plus dim known rooms from the native map store.",
      accepts_args = true,
      handler = function(args)
        local words = {}
        for word in tostring(args or ""):gmatch("%S+") do
          words[#words + 1] = word
        end
        handle_command(words)
      end,
    })
    if id then
      command_id = id
    else
      print("[mapview] command registration failed: " .. tostring(err))
    end
  end

  print("[mapview] Loaded - hybrid minimap/mapper visualization")
  print("[mapview] Use /mapview for help")
end

function M.on_unload()
  pointer_targets = {}
  pointer_down = nil
  -- Save settings
  store.set({settings = settings})
  store.save()

  -- The loader drops a plugin's commands on unload; unregistering here keeps a
  -- manual reload from colliding with its own leftover record.
  if command and command_id then
    pcall(command.unregister, command_id)
    command_id = nil
  end

  print("[mapview] Unloaded")
end

--------------------------------------------------------------------------------
-- Public API
--------------------------------------------------------------------------------

function M.pan(dx, dy)
  dx, dy = tonumber(dx), tonumber(dy)
  if not dx or not dy or dx ~= math.floor(dx) or dy ~= math.floor(dy) then
    return nil, "pan offsets must be integers"
  end
  viewport.dx, viewport.dy = viewport.dx + dx, viewport.dy + dy
  pointer_down = nil
  return true
end

local function fallback_areas()
  local mapper = plugin.get("mapper")
  local grouped = {}
  for _, room in pairs(mapper and mapper.get_rooms and mapper.get_rooms() or {}) do
    local name = room.area or "Unknown"
    local entry = grouped[name] or { name = name, rooms = 0, placed = 0 }
    entry.rooms = entry.rooms + 1
    if room.x ~= nil and room.y ~= nil then entry.placed = entry.placed + 1 end
    grouped[name] = entry
  end
  local result = {}
  for _, entry in pairs(grouped) do result[#result + 1] = entry end
  table.sort(result, function(a, b) return a.name < b.name end)
  return result
end

function M.areas()
  local native = resolve_native_map()
  if native and type(native.areas) == "function" then
    local ok, result = pcall(native.areas)
    if ok and type(result) == "table" then
      if type(native.area_rooms) == "function" and type(native.get_room) == "function" then
        for _, entry in ipairs(result) do
          if entry.placed == nil then
            local placed = 0
            local rooms_ok, ids = pcall(native.area_rooms, entry.id or entry.name)
            if rooms_ok then
              for _, id in ipairs(ids or {}) do
                local room_ok, room = pcall(native.get_room, id)
                if room_ok and room and room.x ~= nil and room.y ~= nil
                    and room.z ~= nil then
                  placed = placed + 1
                end
              end
            end
            entry.placed = placed
          end
        end
      end
      return result
    end
  end
  return fallback_areas()
end

function M.z_levels(area)
  local native = resolve_native_map()
  if native and type(native.z_levels) == "function" then
    local ok, result = pcall(native.z_levels, area)
    if ok and type(result) == "table" then return result end
  end
  local wanted = tostring(area or "")
  for _, entry in ipairs(M.areas()) do
    if tostring(entry.id) == wanted or entry.name:lower() == wanted:lower() then
      wanted = entry.name
      break
    end
  end
  local levels = {}
  if native and type(native.area_rooms) == "function" and type(native.get_room) == "function" then
    local ok, ids = pcall(native.area_rooms, area)
    if ok then
      for _, id in ipairs(ids or {}) do
        local room_ok, room = pcall(native.get_room, id)
        if room_ok and room and room.x ~= nil and room.y ~= nil and room.z ~= nil then
          local level = levels[room.z] or { z = room.z, rooms = 0,
            x1 = room.x, y1 = room.y, x2 = room.x, y2 = room.y }
          level.rooms = level.rooms + 1
          level.x1, level.y1 = math.min(level.x1, room.x), math.min(level.y1, room.y)
          level.x2, level.y2 = math.max(level.x2, room.x), math.max(level.y2, room.y)
          levels[room.z] = level
        end
      end
    end
  else
    local mapper = plugin.get("mapper")
    for _, room in pairs(mapper and mapper.get_rooms and mapper.get_rooms() or {}) do
      if room.area == wanted and room.x ~= nil and room.y ~= nil then
        local z = room._store_z or 0
        local level = levels[z] or { z = z, rooms = 0,
          x1 = room.x, y1 = room.y, x2 = room.x, y2 = room.y }
        level.rooms = level.rooms + 1
        level.x1, level.y1 = math.min(level.x1, room.x), math.min(level.y1, room.y)
        level.x2, level.y2 = math.max(level.x2, room.x), math.max(level.y2, room.y)
        levels[z] = level
      end
    end
  end
  local result = {}
  for _, level in pairs(levels) do result[#result + 1] = level end
  table.sort(result, function(a, b) return a.z < b.z end)
  return result
end

function M.set_area(area)
  if area == nil or tostring(area):lower() == "here" then return M.recenter() end
  local wanted, selected = tostring(area), nil
  for _, entry in ipairs(M.areas()) do
    if tostring(entry.id) == wanted or entry.name:lower() == wanted:lower() then
      selected = entry; break
    end
  end
  if not selected then return nil, "unknown map area '" .. wanted .. "'" end
  local levels = M.z_levels(selected.id or selected.name)
  if #levels == 0 then return nil, "area has no placed rooms" end
  local level = levels[1]
  for _, candidate in ipairs(levels) do
    if candidate.z == 0 then level = candidate; break end
    if candidate.rooms > level.rooms
        or (candidate.rooms == level.rooms and candidate.z < level.z) then
      level = candidate
    end
  end
  viewport = { dx = 0, dy = 0, floor = 0, area = selected.name,
    area_id = selected.id, base_z = level.z,
    cx = math.floor((level.x1 + level.x2) / 2),
    cy = math.floor((level.y1 + level.y2) / 2) }
  pointer_down = nil
  return true, selected
end

function M.set_floor(z)
  z = tonumber(z)
  if not z or z ~= math.floor(z) then return nil, "floor must be an integer" end
  local base = viewport.base_z
  if base == nil then
    local native, mapper = resolve_native_map(), plugin.get("mapper")
    local current = mapper and mapper.current_room and mapper.current_room()
    local stored = stored_current_room(native, current)
    base = stored and stored.z or 0
  end
  viewport.floor = z - base
  pointer_down = nil
  return true
end

function M.change_floor(delta)
  delta = tonumber(delta)
  if not delta or delta ~= math.floor(delta) then
    return nil, "floor delta must be an integer"
  end
  viewport.floor = viewport.floor + delta
  pointer_down = nil
  return true
end

function M.recenter()
  viewport = { dx = 0, dy = 0, floor = 0, area = nil,
    area_id = nil, base_z = nil, cx = nil, cy = nil }
  pointer_down = nil
  return true
end

function M.viewport_state()
  return { dx = viewport.dx, dy = viewport.dy, floor = viewport.floor,
    area = viewport.area, area_id = viewport.area_id,
    z = viewport.base_z and viewport.base_z + viewport.floor or nil }
end

function M.on_pointer(event)
  if type(event) ~= "table" then return false end
  if event.kind == "cancel" then pointer_down = nil; return false end
  if event.button ~= "left" then return false end
  local key = cell_key(tonumber(event.y) or -1, tonumber(event.x) or -1)
  local room_id = event.inside ~= false and pointer_targets[key] or nil
  if event.kind == "down" then
    pointer_down = room_id and { key = key, room_id = room_id } or nil
    return pointer_down ~= nil
  end
  if event.kind ~= "up" then return false end
  local pressed = pointer_down
  pointer_down = nil
  if not pressed or pressed.key ~= key or pressed.room_id ~= room_id then
    return false
  end
  local mapper = plugin.get("mapper")
  local current = mapper and mapper.current_room and mapper.current_room()
  if current and current.id == room_id then
    print("[mapview] Already in " .. tostring(current.name or ("room " .. room_id)))
    return true
  end
  local ok, result, err
  if mapper and type(mapper.walk_to_room) == "function" then
    ok, result, err = pcall(mapper.walk_to_room, room_id, { avoid_locked = true })
  elseif mapper and type(mapper.go) == "function" then
    ok, result, err = pcall(mapper.go, room_id, { avoid_locked = true })
  elseif mapper and type(mapper.go_to_room) == "function" then
    ok, result, err = pcall(mapper.go_to_room, room_id, { avoid_locked = true })
  else
    print("[mapview] Mapper walking is unavailable")
    return true
  end
  if not ok or not result then
    print("[mapview] Cannot walk to room " .. room_id .. ": "
      .. tostring(ok and err or result or "unreachable"))
  else print("[mapview] Walking to room " .. room_id) end
  return true
end

-- Get current settings
function M.get_settings()
  local result = {}
  for k, v in pairs(settings) do
    result[k] = v
  end
  return result
end

-- Set a setting
function M.set_setting(key, value)
  if settings[key] ~= nil then
    settings[key] = value
    return true
  end
  return false
end

-- Get color definitions (for customization)
function M.get_colors()
  local result = {}
  for k, v in pairs(colors) do
    if type(v) == "table" then
      result[k] = {v[1], v[2], v[3]}
    end
  end
  return result
end

-- Set a color
function M.set_color(name, r, g, b)
  if colors[name] then
    colors[name] = {r, g, b}
    return true
  end
  return false
end

return M
