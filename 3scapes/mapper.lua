-- Mapper Plugin for Lera
-- Tracks rooms via GMCP Room.Info and renders a minimal ASCII map.
-- New Lera builds persist every room change in the native map module; older
-- builds keep the legacy mapper.json behavior unchanged.
-- The first native load imports mapper.json without deleting it and records a
-- completion marker in map metadata. Native persistence requires the Map API
-- introduced by lundmark/lera#140.

local M = {}
M.name = "mapper"
M.version = "1.0"
M.priority = 60

local MAP_STORE_UNAVAILABLE = "map store unavailable (needs a Lera build with "
  .. "the native map module); using legacy mapper.json"

-- Lera exposes the session-owned map as a global. Requiring it as a module is
-- also supported and makes the plugin usable in small test/profile harnesses.
local native_map = type(rawget(_G, "map")) == "table" and rawget(_G, "map") or nil
if not native_map then
  local ok, mod = pcall(require, "map")
  if ok and type(mod) == "table" then native_map = mod end
end
if native_map and (type(native_map.upsert_room) ~= "function"
    or type(native_map.neighbourhood) ~= "function") then
  native_map = nil
end

--------------------------------------------------------------------------------
-- State
--------------------------------------------------------------------------------

local map = {
  rooms = {},           -- id -> room table
  current_room_id = nil,
  current_layer = "default",
  waypoints = {},       -- name -> room_id
}

local store_id_by_ext = {}
local store_ext_by_id = {}
local store_flags_by_ext = {}
local owned_store_ids = {}
local owned_store_exts = {}
local persisted_owned_store_exts = {}
local OWNED_ROOMS_META = "plugin.mapper.owned_room_ext_ids"
-- Survives a plugin module reload so mapview cannot reuse a cache entry from a
-- previous mapper instance whose write counter happened to have the same value.
local store_write_version = (tonumber(rawget(_G, "__mapper_store_write_version")) or 0) + 1
rawset(_G, "__mapper_store_write_version", store_write_version)
local store_failure_reported = false
local last_store_error = nil
local store_unavailable_message = MAP_STORE_UNAVAILABLE
local layer_z = {}

local command_id = nil
local roominfo_callback_id = nil

-- require("command") is optional: a profile that never required 'commands' has
-- no registry, and the mapping itself still works.
local command
do
  local ok, mod = pcall(require, "command")
  if ok then command = mod end
end

-- Room names matching one of these (case-insensitive plain substring, not a
-- Lua pattern) come from an area that reports no per-room identity -- see
-- process_room's is_ignored check below for why mapping such an area
-- corrupts the rest of the map. Ships with one entry covering the Chaos Sea.
local ignore_patterns = { "of the sea of chaos" }

--------------------------------------------------------------------------------
-- Direction mappings
--------------------------------------------------------------------------------

-- Only cardinal directions can be mapped on a 2D grid
local cardinal_offsets = {
  n = {0, -1}, s = {0, 1}, e = {1, 0}, w = {-1, 0},
  ne = {1, -1}, nw = {-1, -1}, se = {1, 1}, sw = {-1, 1},
}

-- Normalize long direction names to short form
local dir_short = {
  north = "n", south = "s", east = "e", west = "w",
  northeast = "ne", northwest = "nw", southeast = "se", southwest = "sw",
}

local function normalize_dir(dir)
  return dir_short[dir] or dir
end

-- Check if direction is cardinal (can be mapped on 2D grid)
local function is_cardinal(dir)
  local d = normalize_dir(dir)
  return cardinal_offsets[d] ~= nil
end

-- Positioning only. This names the opposite of a direction so the room we just
-- walked into can tell us which way we came, and it is never used to write a
-- connection: inventing a reverse edge is the bug this design removed.
local dir_reverse = {
  n = "s", s = "n", e = "w", w = "e",
  ne = "sw", sw = "ne", nw = "se", se = "nw",
  u = "d", d = "u",
}

-- Compass order, used only to make the direction search below deterministic
-- when a room has two exits to the same destination. pairs() order is
-- unspecified, so without this a two-exit room could be positioned differently
-- from one run to the next.
local dir_rank = {
  n = 1, ne = 2, e = 3, se = 4, s = 5, sw = 6, w = 7, nw = 8, u = 9, d = 10,
}

local function dir_before(a, b)
  local ra, rb = dir_rank[a], dir_rank[b]
  if ra and rb then return ra < rb end
  if ra then return true end
  if rb then return false end
  return a < b
end

-- The compass-first direction in `connections` that leads to `target`, or nil.
local function direction_to(connections, target)
  local best = nil
  for dir, dest in pairs(connections or {}) do
    if dest == target and (best == nil or dir_before(dir, best)) then
      best = dir
    end
  end
  return best
end

--------------------------------------------------------------------------------
-- Persistence
--------------------------------------------------------------------------------

local has_store = (type(store) == "table" and type(store.get) == "function")

local function area_key(area)
  return area or ""
end

local function remember_layer(area, layer, z)
  local key = area_key(area)
  layer_z[key] = layer_z[key] or {}
  layer_z[key][layer or "default"] = z or 0
end

local function z_for_layer(area, layer)
  local key = area_key(area)
  local layers = layer_z[key]
  if not layers then
    layers = { default = 0 }
    layer_z[key] = layers
  end
  layer = layer or "default"
  if layers[layer] ~= nil then return layers[layer] end
  local next_z = 1
  for _, z in pairs(layers) do
    if z >= next_z then next_z = z + 1 end
  end
  layers[layer] = next_z
  return next_z
end

local function virtual_flags(flags, virtual)
  flags = tonumber(flags) or 0
  local flag = native_map and native_map.FLAG_VIRTUAL or 1
  local present = math.floor(flags / flag) % 2 == 1
  if virtual and not present then return flags + flag end
  if not virtual and present then return flags - flag end
  return flags
end

local function store_must(value, err)
  if value == nil then error(err or "native map operation failed", 0) end
  return value
end

local function store_write_result(ok, err)
  if ok then
    store_failure_reported = false
    return true
  end
  err = tostring(err or "native map operation failed")
  last_store_error = err
  local printed = false
  if not store_failure_reported then
    print("[mapper] map store write failed: " .. err)
    store_failure_reported = true
    printed = true
  end
  return false, err, printed
end

local function advance_store_version()
  store_write_version = store_write_version + 1
  rawset(_G, "__mapper_store_write_version", store_write_version)
end

local function store_room_layer(room)
  local user_data = room.user_data
  if type(user_data) == "table" then
    if type(user_data.mapper) == "table" and type(user_data.mapper.layer) == "string" then
      return user_data.mapper.layer
    end
    if type(user_data.legacy) == "table" and type(user_data.legacy.layer) == "string" then
      return user_data.legacy.layer
    end
  end
  if room.z == nil or room.z == 0 then return "default" end
  return "z:" .. tostring(room.z)
end

local function store_room_owned(room)
  local user_data = room.user_data
  return type(user_data) == "table"
    and (type(user_data.mapper) == "table" or type(user_data.legacy) == "table")
end

local function restore_owned_store_exts(value)
  if type(value) ~= "string" then return end
  for token in value:gmatch("[^,]+") do
    local id = tonumber(token)
    if id and id == math.floor(id) and tostring(id) == token then
      owned_store_exts[token] = true
      persisted_owned_store_exts[token] = true
    end
  end
end

local function encoded_owned_store_exts(extra_ext)
  local seen, ext_ids = {}, {}
  for ext_id in pairs(owned_store_exts) do
    if not seen[ext_id] then seen[ext_id], ext_ids[#ext_ids + 1] = true, ext_id end
  end
  if extra_ext and not seen[extra_ext] then ext_ids[#ext_ids + 1] = extra_ext end
  table.sort(ext_ids, function(a, b) return tonumber(a) < tonumber(b) end)
  return table.concat(ext_ids, ",")
end

local function mark_ownership_index_persisted()
  persisted_owned_store_exts = {}
  for ext_id in pairs(owned_store_exts) do persisted_owned_store_exts[ext_id] = true end
end

local function numeric_ext_id(ext_id)
  if type(ext_id) ~= "string" then return nil end
  local id = tonumber(ext_id)
  if not id or id ~= math.floor(id) or tostring(id) ~= ext_id then return nil end
  return id
end

local function legacy_room_from_store(stored)
  local id = numeric_ext_id(stored.ext_id)
  if not id then return nil end
  local layer = store_room_layer(stored)
  local room = {
    id = id,
    name = stored.name or "Unknown",
    area = stored.area,
    exits = {},
    connections = {},
    x = stored.x or 0,
    y = stored.y or 0,
    layer = layer,
    virtual = virtual_flags(stored.flags, true) == (stored.flags or 0),
    last_seen = stored.last_seen or 0,
    _store_z = stored.z or 0,
  }
  remember_layer(stored.area, layer, stored.z or 0)
  for dir, exit in pairs(stored.exits or {}) do
    room.exits[#room.exits + 1] = dir
    local target_ext = exit.to_ext_id
    if not target_ext and exit.to then target_ext = store_ext_by_id[exit.to] end
    local target = numeric_ext_id(target_ext)
    if target and target ~= id then room.connections[dir] = target end
  end
  table.sort(room.exits, dir_before)
  return room
end

local function collect_store_room_ids()
  local ids = {}
  local seen = {}
  local areas, areas_err = native_map.areas()
  if areas == nil and areas_err ~= nil then error(areas_err, 0) end
  if type(areas) == "table" then
    for _, area in ipairs(areas) do
      local area_ids, area_err = native_map.area_rooms(area.id)
      if area_ids == nil and area_err ~= nil then error(area_err, 0) end
      if type(area_ids) == "table" then
        for _, id in ipairs(area_ids) do
          if not seen[id] then seen[id], ids[#ids + 1] = true, id end
        end
      end
    end
  end
  -- area_rooms cannot enumerate rooms without an area and find is capped at
  -- 500. This seeds the working set; process_room recovers any omitted room by
  -- external ID before it can be treated as new.
  local found, find_err = native_map.find({ limit = 500 })
  if found == nil and find_err ~= nil then error(find_err, 0) end
  if type(found) == "table" then
    for _, entry in ipairs(found) do
      if not seen[entry.id] then seen[entry.id], ids[#ids + 1] = true, entry.id end
    end
  end
  return ids
end

local function hydrate_from_store()
  map.rooms, map.waypoints = {}, {}
  store_id_by_ext, store_ext_by_id = {}, {}
  store_flags_by_ext, owned_store_ids = {}, {}
  owned_store_exts, persisted_owned_store_exts = {}, {}
  layer_z = {}

  -- find() has a hard 500-row cap. Keep a compact ownership index so clear can
  -- still reach mapper rooms hidden behind unrelated or area-less records.
  local meta_ok, owned_meta, meta_err = pcall(native_map.meta_get, OWNED_ROOMS_META)
  if not meta_ok then error(owned_meta, 0) end
  if owned_meta == nil and meta_err ~= nil then error(meta_err, 0) end
  restore_owned_store_exts(owned_meta)

  local stored_rooms = {}
  for _, store_id in ipairs(collect_store_room_ids()) do
    local stored, get_err = native_map.get_room(store_id)
    if stored == nil and get_err ~= nil then error(get_err, 0) end
    if stored then
      stored_rooms[#stored_rooms + 1] = stored
      if stored.ext_id then
        store_id_by_ext[stored.ext_id] = store_id
        store_ext_by_id[store_id] = stored.ext_id
        store_flags_by_ext[stored.ext_id] = stored.flags or 0
      end
      if store_room_owned(stored) then
        owned_store_ids[store_id] = true
        if stored.ext_id and numeric_ext_id(stored.ext_id) then
          owned_store_exts[stored.ext_id] = true
        end
      end
    end
  end
  -- Resolve exit target IDs only after the external-id cache is complete.
  for _, stored in ipairs(stored_rooms) do
    local room = legacy_room_from_store(stored)
    if room and not M.is_ignored(room.name) then map.rooms[room.id] = room end
  end

  local current_layer, layer_err = native_map.meta_get("legacy.current_layer")
  if current_layer == nil and layer_err ~= nil then error(layer_err, 0) end
  if type(current_layer) == "string" and current_layer ~= "" then
    map.current_layer = current_layer
  else
    map.current_layer = "default"
  end

  local waypoints, waypoints_err = native_map.list_waypoints()
  if waypoints == nil and waypoints_err ~= nil then error(waypoints_err, 0) end
  if type(waypoints) == "table" then
    for name, store_id in pairs(waypoints) do
      local stored, get_err = native_map.get_room(store_id)
      if stored == nil and get_err ~= nil then error(get_err, 0) end
      local room_id = stored and numeric_ext_id(stored.ext_id)
      if room_id then map.waypoints[name] = room_id end
    end
  end
end

local function legacy_store_snapshot()
  if not has_store then return nil, false end
  if type(store.load) == "function" then
    local ok, err = pcall(store.load)
    if not ok then error(err, 0) end
  end
  local ok, data = pcall(store.get)
  if not ok then error(data, 0) end
  if type(data) == "table" then return data, true end
  return nil, data ~= nil
end

local function migrate_legacy_store()
  local imported, imported_err = native_map.meta_get("plugin.mapper.legacy_imported")
  if imported == nil and imported_err ~= nil then error(imported_err, 0) end
  if imported == "1" then return end
  local legacy_data, legacy_present = legacy_store_snapshot()
  -- No argument is intentional: the native API loads this plugin's mapper
  -- store itself. Passing store.get() would miss disk data not loaded yet.
  local counts, err = native_map.import_legacy()
  -- The native loader reports the same error for a missing file and one it
  -- could not decode. Only treat it as absence when our own store snapshot
  -- agrees that there was no legacy value to import.
  local complete = counts
    or (err == "legacy mapper data is unavailable" and not legacy_present)
  if complete then
    if counts and legacy_data and type(legacy_data.rooms) == "table" then
      local old_index, index_err = native_map.meta_get(OWNED_ROOMS_META)
      if old_index == nil and index_err ~= nil then error(index_err, 0) end
      restore_owned_store_exts(old_index)
      for key, room in pairs(legacy_data.rooms) do
        if type(room) == "table" then
          local value = room.id ~= nil and room.id or key
          local ext_id
          if type(value) == "string" and numeric_ext_id(value) then
            ext_id = value
          elseif type(value) == "number" and value == math.floor(value) then
            ext_id = string.format("%.0f", value)
          end
          if ext_id then owned_store_exts[ext_id] = true end
        end
      end
      local encoded = encoded_owned_store_exts()
      if encoded ~= "" then
        store_must(native_map.meta_set(OWNED_ROOMS_META, encoded))
        mark_ownership_index_persisted()
      end
    end
    store_must(native_map.meta_set("plugin.mapper.legacy_imported", "1"))
  else
    print("[mapper] legacy import failed: "
      .. tostring(err or "native map operation failed") .. "; will retry next load")
  end
end

local function write_room_to_store(room)
  if not native_map then return true end
  local ext_id = tostring(room.id)
  local store_id = store_id_by_ext[ext_id]
  local cached_store_id = store_id
  if not store_id then
    local lookup_ok, lookup_result, lookup_err = pcall(native_map.room_by_ext, ext_id)
    if not lookup_ok then return store_write_result(false, lookup_result) end
    if lookup_result == nil and lookup_err ~= nil then
      return store_write_result(false, lookup_err)
    end
    store_id = lookup_result
  end
  local flags = store_flags_by_ext[ext_id]
  local store_owned = store_id and owned_store_ids[store_id] == true or false
  if store_id and (flags == nil or cached_store_id == nil) then
    local get_ok, stored, get_err = pcall(native_map.get_room, store_id)
    if not get_ok then return store_write_result(false, stored) end
    if stored == nil and get_err ~= nil then return store_write_result(false, get_err) end
    flags = stored and stored.flags or 0
    store_owned = stored and store_room_owned(stored) or false
  end
  local will_own = store_id == nil or store_owned
  local persist_ownership = will_own and not persisted_owned_store_exts[ext_id]
  flags = virtual_flags(flags or 0, room.virtual)
  local z = room._store_z
  if z == nil then z = z_for_layer(room.area, room.layer) end

  local ok, result, batch_err = pcall(native_map.batch, function()
    local fields = {
      ext_id = ext_id,
      name = room.name or "Unknown",
      flags = flags,
      last_seen = room.last_seen or lera.time(),
    }
    if room.area then fields.area = room.area end
    if not store_id then
      fields.first_seen = room.last_seen or lera.time()
      fields.user_data = { mapper = { layer = room.layer or "default" } }
    end
    local id = store_must(native_map.upsert_room(fields))
    store_must(native_map.set_position(id, room.x or 0, room.y or 0, z))

    local existing = store_must(native_map.exits(id))
    local exit_set = {}
    for _, dir in ipairs(room.exits or {}) do exit_set[dir] = true end
    for _, exit in ipairs(existing) do
      if not exit_set[exit.dir] then store_must(native_map.remove_exit(id, exit.dir)) end
    end
    for _, dir in ipairs(room.exits or {}) do
      local destination = room.connections[dir]
      local fields_for_exit = {}
      if destination and destination ~= room.id then
        fields_for_exit.to_ext = tostring(destination)
      end
      store_must(native_map.add_exit(id, dir, fields_for_exit))
    end
    if persist_ownership then
      store_must(native_map.meta_set(OWNED_ROOMS_META, encoded_owned_store_exts(ext_id)))
    end
    return id
  end)
  if not ok or result == nil then
    return store_write_result(false, ok and batch_err or result)
  end

  store_id_by_ext[ext_id] = result
  store_ext_by_id[result] = ext_id
  store_flags_by_ext[ext_id] = flags
  if will_own then
    owned_store_ids[result] = true
    owned_store_exts[ext_id] = true
    if persist_ownership then mark_ownership_index_persisted() end
  end
  room._store_z = z
  advance_store_version()
  store_write_result(true)
  return true
end

local function save_map()
  if native_map then return end
  if not has_store then return end

  local save_data = {
    rooms = {},
    current_layer = map.current_layer,
    waypoints = map.waypoints,
  }

  for id, room in pairs(map.rooms) do
    save_data.rooms[tostring(id)] = {
      id = room.id,
      name = room.name,
      area = room.area,
      exits = room.exits,
      connections = room.connections,
      x = room.x,
      y = room.y,
      layer = room.layer,
      virtual = room.virtual,
      last_seen = room.last_seen,
    }
  end

  store.set(save_data)
  store.save()
end

local function load_map()
  if native_map then
    -- Opening the native store is lazy. Function presence alone cannot prove
    -- that its database/schema is usable, so force one harmless read first.
    local ok, stats, err = pcall(native_map.stats)
    if ok and stats ~= nil then
      local load_ok, load_err = pcall(function()
        migrate_legacy_store()
        hydrate_from_store()
      end)
      if load_ok then return end
      ok, stats, err = false, load_err, nil
    end
    local reason = ok and err or stats
    reason = tostring(reason or "native map operation failed")
    store_unavailable_message = "map store unavailable (" .. reason
      .. "); using legacy mapper.json"
    native_map = nil
    print("[mapper] " .. store_unavailable_message)
  end
  if not has_store then return end

  store.load()
  local data = store.get()
  if not data then return end

  map.rooms = {}
  if data.rooms then
    for id_str, room in pairs(data.rooms) do
      local id = tonumber(id_str) or tonumber(room.id)
      if id then
        map.rooms[id] = {
          id = id,
          name = room.name or "Unknown",
          area = room.area,
          exits = room.exits or {},
          connections = room.connections or {},
          x = room.x or 0,
          y = room.y or 0,
          layer = room.layer or "default",
          virtual = room.virtual or false,
          last_seen = room.last_seen or 0,
        }
      end
    end
  end

  map.current_layer = data.current_layer or "default"
  map.waypoints = data.waypoints or {}

  -- Repair a map saved before unmappable areas were refused: drop any node whose
  -- name matches an ignore pattern, then drop every edge that pointed at one of
  -- them, plus any self-referential edge. A dangling edge is worse than a
  -- missing one -- pathfinding would target a node that no longer exists.
  local removed = {}
  for id, room in pairs(map.rooms) do
    if M.is_ignored(room.name) then
      map.rooms[id] = nil
      removed[id] = true
    end
  end
  for id, room in pairs(map.rooms) do
    for dir, dest in pairs(room.connections) do
      if dest == id or removed[dest] then
        room.connections[dir] = nil
      end
    end
  end
end

--------------------------------------------------------------------------------
-- Room Processing (fed by roominfo's GMCP Room.Info snapshot)
--------------------------------------------------------------------------------

local function hydrate_room_by_ext(room_id)
  if not native_map then return nil end
  local ext_id = tostring(room_id)
  local lookup_ok, store_id, lookup_err = pcall(native_map.room_by_ext, ext_id)
  if not lookup_ok then return nil, store_id end
  if not store_id then return nil, lookup_err end
  local get_ok, stored, get_err = pcall(native_map.get_room, store_id)
  if not get_ok then return nil, stored end
  if not stored then return nil, get_err end
  store_id_by_ext[ext_id] = store_id
  store_ext_by_id[store_id] = ext_id
  store_flags_by_ext[ext_id] = stored.flags or 0
  if store_room_owned(stored) then
    owned_store_ids[store_id] = true
    owned_store_exts[ext_id] = true
  end
  local room = legacy_room_from_store(stored)
  if room and not M.is_ignored(room.name) then map.rooms[room_id] = room end
  return room
end

-- Core room processing logic - called when we detect a room change
local function process_room(rid, name, exits, destinations, area)
  if not rid or rid == 0 then return end

  -- An area that reports no per-room identity cannot be mapped, and mapping it
  -- corrupts the map of everywhere else. Refuse the room, and also drop the
  -- positioning anchor: leaving current_room_id pointing into an unmappable
  -- area is what makes the first real room entered on the way out position
  -- itself relative to a node that is not a room.
  if M.is_ignored(name) then
    map.current_room_id = nil
    return
  end

  name = name or "Unknown"
  -- Strip exits from name if present: "Room Name (exits)" -> "Room Name"
  name = name:gsub("%s*%([^)]*%)%s*$", "")
  -- Collapse multiple spaces into single space and trim
  name = name:gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")

  -- Get or create room
  local room = map.rooms[rid]
  -- area_rooms cannot enumerate area-less rooms and find is capped at 500.
  -- Recover a single omitted room before deciding this external ID is new, so
  -- its persisted position is never replaced with a fresh origin.
  if not room then
    local hydration_err
    room, hydration_err = hydrate_room_by_ext(rid)
    -- A failed lookup is not proof that the room is new. Abort this snapshot
    -- rather than assigning an origin and overwriting a persisted position.
    if hydration_err ~= nil then
      store_write_result(false, hydration_err)
      return
    end
  end
  local is_new_room = (room == nil)

  if not room then
    room = {
      id = rid,
      name = name,
      area = area,
      exits = {},
      connections = {},
      x = 0,
      y = 0,
      layer = map.current_layer,
      virtual = false,
      last_seen = lera.time(),
    }
    map.rooms[rid] = room
  else
    room.name = name
    if area then room.area = area end
    room.last_seen = lera.time()
  end

  -- Exits and their destinations come straight from Room.Info: there is nothing
  -- to learn by walking, so no mapping mode and no pending move.
  local exit_set = {}
  room.exits = {}
  for _, dir in ipairs(exits or {}) do
    local short = normalize_dir(dir)
    exit_set[short] = true
    table.insert(room.exits, short)
  end

  -- Rebuild connections from the snapshot, but delete only what the snapshot
  -- actually contradicts. A destination of 0 means "this exit exists, but the
  -- server could not resolve where it goes right now" -- find_object does not
  -- load an idle room -- so an exit that is still an exit keeps whatever
  -- destination an earlier visit learned. Dropping it would push the graph
  -- towards backward-only edges, which is the one direction mapview's
  -- correlation cannot follow. A direction that has left the exit set entirely
  -- is gone for real, which is what still sheds the invented reverse edges an
  -- older map carries: an invented direction was never an exit.
  local kept = {}
  for dir, dest in pairs(room.connections) do
    if exit_set[dir] then kept[dir] = dest end
  end
  room.connections = kept

  for dir, dest in pairs(destinations or {}) do
    -- A destination of 0 means the server reported the exit but no usable id.
    -- Recording it would point pathfinding at a room that does not exist. A
    -- destination equal to this room's OWN id is equally useless -- a
    -- self-referential edge cannot move you anywhere -- and it is the signature
    -- of an area whose rooms all share one id.
    if dest and dest > 0 and dest ~= rid then
      room.connections[normalize_dir(dir)] = dest
    end
  end

  -- Position the room on first sight, relative to where we came from.
  local previous_id = map.current_room_id
  if is_new_room and previous_id and previous_id ~= rid then
    local prev = map.rooms[previous_id]
    if prev then
      -- First ask the room we came from where it thought this exit led. That
      -- answer is systematically missing on first discovery: the mudlib resolves
      -- a destination with find_object, which does not load an object, and an
      -- idle room destructs itself -- so a quiet area reports 0 for the room
      -- ahead exactly when it is new to us, and a 0 is never recorded as a
      -- connection.
      local dir = direction_to(prev.connections, rid)
      if not dir then
        -- Fall back to the back-edge in the room we just entered. Its snapshot
        -- was built while the previous room was certainly loaded, so the
        -- destination pointing back at it is reliably present. Inverting it
        -- yields the direction travelled -- a direction only; no connection is
        -- written from it.
        local back = direction_to(room.connections, previous_id)
        if back then dir = dir_reverse[back] end
      end
      if dir and is_cardinal(dir) and not room.virtual then
        local offset = cardinal_offsets[dir]
        room.x = prev.x + offset[1]
        room.y = prev.y + offset[2]
        room.layer = prev.layer
      elseif dir then
        room.layer = prev.layer .. "_" .. dir
        room.x = 0
        room.y = 0
        map.current_layer = room.layer
      end
    end
  end

  map.current_room_id = rid

  if room.layer then
    map.current_layer = room.layer
  end

  -- The native store is authoritative and is updated on every Room.Info
  -- change. Multiple coordinates may intentionally collide; the store keeps
  -- every room and mapview resolves a display winner per cell at render time.
  write_room_to_store(room)
end

--------------------------------------------------------------------------------
-- Command handler (/map commands)
--------------------------------------------------------------------------------

local function handle_map_command(args)
  local cmd = args[1] or "help"

  if cmd == "start" or cmd == "on" then
    M.start_mapping()

  elseif cmd == "stop" or cmd == "off" then
    M.stop_mapping()

  elseif cmd == "toggle" then
    M.toggle_mapping()

  elseif cmd == "status" then
    print("[mapper] Mapping: always on")
    local room = map.rooms[map.current_room_id]
    if room then
      print("[mapper] Room: " .. room.name .. " (id=" .. room.id .. ")")
      print("[mapper] Position: " .. room.x .. "," .. room.y .. " layer=" .. room.layer)
      print("[mapper] Exits: " .. table.concat(room.exits or {}, ", "))
      local conn_count = 0
      for _ in pairs(room.connections) do conn_count = conn_count + 1 end
      print("[mapper] Connections: " .. conn_count)
    end

  elseif cmd == "resync" then
    print("[mapper] Resync is unnecessary - GMCP exit destinations keep the map in sync")

  elseif cmd == "wp" or cmd == "waypoint" then
    local name = args[2]
    if not name then
      print("[mapper] Usage: /map wp <name>")
    else
      M.set_waypoint(name)
    end

  elseif cmd == "wps" or cmd == "waypoints" then
    local wps = M.list_waypoints()
    if #wps == 0 then
      print("[mapper] No waypoints set")
    else
      print("[mapper] Waypoints:")
      for _, wp in ipairs(wps) do
        print("  " .. wp.name .. " -> " .. wp.room_name .. " (id=" .. wp.room_id .. ")")
      end
    end

  elseif cmd == "delwp" then
    local name = args[2]
    if not name then
      print("[mapper] Usage: /map delwp <name>")
    else
      if M.remove_waypoint(name) then
        -- already prints
      else
        print("[mapper] Waypoint '" .. name .. "' not found")
      end
    end

  elseif cmd == "virtual" then
    M.mark_virtual()

  elseif cmd == "unvirtual" then
    M.unmark_virtual()

  elseif cmd == "stats" then
    local s = M.stats()
    print("[mapper] Rooms: " .. s.rooms .. " (" .. s.virtual_rooms .. " virtual)")
    print("[mapper] Connections: " .. s.connections)
    print("[mapper] Waypoints: " .. s.waypoints)
    print("[mapper] Layers: " .. #s.layers)
    print("[mapper] Mapping: always on")
    if s.store_error then print("[mapper] Last map store error: " .. s.store_error) end
    if not native_map then print("[mapper] " .. store_unavailable_message) end

  elseif cmd == "clear" then
    print("[mapper] Are you sure? Type: /map clear confirm")
    if args[2] == "confirm" then
      M.clear()
    end

  elseif cmd == "find" then
    local pattern = args[2]
    if not pattern then
      print("[mapper] Usage: /map find <name>")
    else
      local results = M.find(pattern)
      if #results == 0 then
        print("[mapper] No rooms matching '" .. pattern .. "'")
      else
        print("[mapper] Found " .. #results .. " rooms:")
        for i, room in ipairs(results) do
          if i > 10 then
            print("  ... and " .. (#results - 10) .. " more")
            break
          end
          print("  " .. room.name .. " (id=" .. room.id .. ") " .. room.layer)
        end
      end
    end

  else
    print("[mapper] Commands:")
    print("  /map                    - mapping is always on (GMCP)")
    print("  /map status             - show current room info")
    print("  /map resync             - unnecessary now, kept for old habits")
    print("  /map wp <name>          - set waypoint here")
    print("  /map wps                - list waypoints")
    print("  /map delwp <name>       - delete waypoint")
    print("  /map find <name>        - search rooms by name")
    print("  /map virtual/unvirtual  - mark room as virtual")
    print("  /map stats              - show map statistics")
    print("  /map clear confirm      - delete all map data")
  end
end

-- roominfo is the sole GMCP Room.* subscriber; mapper reads the snapshot it
-- publishes whenever the room changes.
local function on_roominfo_change(new_room, old_room)
  local roominfo = plugin.get("roominfo")
  if not roominfo or not roominfo.room_id then return end
  local rid = roominfo.room_id()
  if not rid or rid <= 0 then return end
  process_room(rid, new_room,
    roominfo.exits and roominfo.exits() or {},
    roominfo.exit_destinations and roominfo.exit_destinations() or {},
    roominfo.area and roominfo.area() or nil)
end

--------------------------------------------------------------------------------
-- Rendering
--------------------------------------------------------------------------------

local chars = {
  room = "#",
  current = "@",
  waypoint = "*",
  virtual = "~",
  unknown = "?",
  h_line = "-",
  v_line = "|",
  ne_line = "/",
  nw_line = "\\",
  se_line = "\\",
  sw_line = "/",
  empty = " ",
}

-- Helper to get external plugin info
local function get_info_lines(rw)
  local lines = {}

  -- Get speedwalk info
  local speedwalk = plugin.get("speedwalk")
  if speedwalk then
    local place = speedwalk.get_current_place()
    if place then
      local info = speedwalk.step_info()
      local step_str = ""
      if info.total > 0 then
        step_str = string.format(" [%d/%d]", info.current, info.total)
      end
      local place_line = place .. step_str
      if #place_line > rw then place_line = place_line:sub(1, rw - 1) .. "~" end
      table.insert(lines, place_line)

      -- Show targets - first try active targets, then fall back to place config
      local targets = speedwalk.get_targets()
      if #targets == 0 then
        -- Try to get from place config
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
        local tgt_line = "T:" .. table.concat(targets, ",")
        if #tgt_line > rw then tgt_line = tgt_line:sub(1, rw - 1) .. "~" end
        table.insert(lines, tgt_line)
      end
    end
  end

  -- Get roominfo (monsters/players in room)
  local roominfo = plugin.get("roominfo")
  if roominfo then
    local monsters = roominfo.monsters()
    local players = roominfo.players()

    if #monsters > 0 then
      local mon_line = "M:" .. table.concat(monsters, ",")
      if #mon_line > rw then mon_line = mon_line:sub(1, rw - 1) .. "~" end
      table.insert(lines, mon_line)
    end

    if #players > 0 then
      local ply_line = "P:" .. table.concat(players, ",")
      if #ply_line > rw then ply_line = ply_line:sub(1, rw - 1) .. "~" end
      table.insert(lines, ply_line)
    end
  end

  return lines
end

function M.render(rect, opts)
  opts = opts or {}
  local show_border = opts.show_border ~= false
  local title = opts.title or "Map"

  local rx, ry, rw, rh
  if type(rect.x) == "function" then
    rx, ry, rw, rh = rect:x(), rect:y(), rect:w(), rect:h()
  else
    rx, ry, rw, rh = rect.x, rect.y, rect.w, rect.h
  end

  if show_border then
    ui.box(rect, "single", title)
    rx, ry, rw, rh = rx + 1, ry + 1, rw - 2, rh - 2
  end

  if rw <= 0 or rh <= 0 then return end

  -- Get info lines to display below map
  local info_lines = get_info_lines(rw)
  local info_height = #info_lines
  local map_height = rh - info_height
  if map_height < 3 then map_height = 3 end  -- minimum map height

  if not map.current_room_id or not map.rooms[map.current_room_id] then
    ui.text(ui.rect(rx, ry, rw, 1), "No map data")
    ui.text(ui.rect(rx, ry + 1, rw, 1), "id=" .. tostring(map.current_room_id))
    -- Still show info lines
    for i, line in ipairs(info_lines) do
      ui.text(ui.rect(rx, ry + map_height + i - 1, rw, 1), line)
    end
    return
  end

  local current = map.rooms[map.current_room_id]

  -- Check if current room is virtual - show info instead of map
  if current.virtual then
    ui.text(ui.rect(rx, ry, rw, 1), "[Virtual Room]")
    ui.text(ui.rect(rx, ry + 2, rw, 1), current.name:sub(1, rw))
    ui.text(ui.rect(rx, ry + 3, rw, 1), "ID: " .. current.id)
    if current.exits and #current.exits > 0 then
      ui.text(ui.rect(rx, ry + 5, rw, 1), "Exits:")
      ui.text(ui.rect(rx, ry + 6, rw, 1), "  " .. table.concat(current.exits, ", "))
    end
    ui.text(ui.rect(rx, ry + rh - 1, rw, 1), "(/map unvirtual to unmark)")
    return
  end

  -- Build reverse waypoint lookup
  local room_waypoints = {}
  for name, rid in pairs(map.waypoints) do
    room_waypoints[rid] = name
  end

  -- Check if current room is unmapped (no connections yet)
  local current_is_unmapped = true
  for _, _ in pairs(current.connections) do
    current_is_unmapped = false
    break
  end

  -- Find all rooms in current layer
  local layer_rooms = {}
  if current_is_unmapped then
    -- Only show current room in isolation
    layer_rooms[map.current_room_id] = current
  else
    for id, room in pairs(map.rooms) do
      if room.layer == current.layer and not room.virtual then
        layer_rooms[id] = room
      end
    end
  end

  -- Grid setup - rooms at even positions, connections at odd
  local grid_w = rw
  local grid_h = map_height
  local center_gx = math.floor(grid_w / 2)
  local center_gy = math.floor(grid_h / 2)
  -- Make center even so rooms land on even positions
  if center_gx % 2 == 1 then center_gx = center_gx - 1 end
  if center_gy % 2 == 1 then center_gy = center_gy - 1 end

  local grid = {}
  for y = 1, grid_h do
    grid[y] = {}
    for x = 1, grid_w do
      grid[y][x] = chars.empty
    end
  end

  local function room_to_grid(room)
    local gx = center_gx + (room.x - current.x) * 2
    local gy = center_gy + (room.y - current.y) * 2
    return gx, gy
  end

  -- Place rooms
  for id, room in pairs(layer_rooms) do
    local gx, gy = room_to_grid(room)
    if gx >= 1 and gx <= grid_w and gy >= 1 and gy <= grid_h then
      if id == map.current_room_id then
        grid[gy][gx] = chars.current
      elseif room_waypoints[id] then
        grid[gy][gx] = chars.waypoint
      else
        grid[gy][gx] = chars.room
      end
    end
  end

  -- Helper to get connection character for a direction
  local function get_conn_char(offset)
    if offset[1] == 0 then
      return chars.v_line
    elseif offset[2] == 0 then
      return chars.h_line
    elseif offset[1] > 0 and offset[2] < 0 then
      return chars.ne_line
    elseif offset[1] < 0 and offset[2] < 0 then
      return chars.nw_line
    elseif offset[1] > 0 and offset[2] > 0 then
      return chars.se_line
    else
      return chars.sw_line
    end
  end

  -- Draw exits and connections
  for id, room in pairs(layer_rooms) do
    local gx, gy = room_to_grid(room)

    -- Draw all exits as connection lines
    for _, exit in ipairs(room.exits or {}) do
      local offset = cardinal_offsets[exit]
      if offset then
        local cx = gx + offset[1]
        local cy = gy + offset[2]

        if cx >= 1 and cx <= grid_w and cy >= 1 and cy <= grid_h then
          grid[cy][cx] = get_conn_char(offset)
        end

        -- Check if this exit leads to an unexplored room
        local target_id = room.connections[exit]
        if not target_id then
          -- Unexplored exit - show ? where the room would be
          local rx = gx + offset[1] * 2
          local ry = gy + offset[2] * 2
          if rx >= 1 and rx <= grid_w and ry >= 1 and ry <= grid_h then
            if grid[ry][rx] == chars.empty then
              grid[ry][rx] = chars.unknown
            end
          end
        end
      end
    end
  end

  -- Render grid
  for y = 1, grid_h do
    local line = ""
    for x = 1, grid_w do
      line = line .. grid[y][x]
    end
    ui.text(ui.rect(rx, ry + y - 1, rw, 1), line)
  end

  -- Render info lines below map
  for i, line in ipairs(info_lines) do
    ui.text(ui.rect(rx, ry + map_height + i - 1, rw, 1), line)
  end
end

--------------------------------------------------------------------------------
-- Public API
--------------------------------------------------------------------------------

-- Ignore list: rooms whose name matches one of these are refused by
-- process_room and purged by load_map. See the ignore_patterns declaration
-- near the top of the file for why.
function M.ignore_pattern(pat)
  if type(pat) ~= "string" or pat == "" then return false end
  for _, p in ipairs(ignore_patterns) do
    if p == pat then return true end
  end
  table.insert(ignore_patterns, pat)
  return true
end

function M.ignored_patterns()
  local copy = {}
  for i, p in ipairs(ignore_patterns) do copy[i] = p end
  return copy
end

function M.is_ignored(name)
  if type(name) ~= "string" then return false end
  local lname = name:lower()
  for _, p in ipairs(ignore_patterns) do
    -- Defensive: ignore_pattern's own type check is meant to be the only way
    -- into this list, but this guard means a hole there (or a future direct
    -- writer) can only ever no-op a stray entry, never crash every caller of
    -- is_ignored/process_room that runs after it.
    if type(p) == "string" and lname:find(p:lower(), 1, true) then return true end
  end
  return false
end

-- Mapping mode is retired: Room.Info names every exit's destination, so
-- connections are learned on sight and there is nothing to switch on. These
-- remain so /map start|stop|toggle and any profile calling them keep working.
function M.start_mapping()
  print("[mapper] Mapping is always on (GMCP Room.Info carries exit destinations)")
end

function M.stop_mapping()
  save_map()
  print("[mapper] Mapping is always on; map saved")
end

function M.is_mapping()
  return true
end

function M.toggle_mapping()
  print("[mapper] Mapping is always on (GMCP Room.Info carries exit destinations)")
  return true
end

-- Waypoint management
function M.set_waypoint(name, room_id)
  room_id = room_id or map.current_room_id
  if not room_id then
    print("[mapper] No current room")
    return false
  end
  local room = map.rooms[room_id]
  if not room then
    print("[mapper] Room not found")
    return false
  end
  if native_map then
    local store_id = store_id_by_ext[tostring(room_id)]
    if not store_id then
      local written, err, printed = write_room_to_store(room)
      if not written then
        if not printed then
          print("[mapper] Waypoint '" .. name .. "' was not set: " .. tostring(err))
        end
        return false
      end
      store_id = store_id_by_ext[tostring(room_id)]
    end
    local ok, result, batch_err = pcall(native_map.batch, function()
      return store_must(native_map.set_waypoint(name, store_id))
    end)
    if not ok or not result then
      local _, err, printed = store_write_result(false, ok and batch_err or result)
      if not printed then
        print("[mapper] Waypoint '" .. name .. "' was not set: " .. err)
      end
      return false
    end
    advance_store_version()
    store_write_result(true)
  end
  map.waypoints[name] = room_id
  save_map()
  print("[mapper] Waypoint '" .. name .. "' set to: " .. room.name)
  return true
end

function M.remove_waypoint(name)
  if map.waypoints[name] then
    if native_map then
      local ok, result, batch_err = pcall(native_map.batch, function()
        return store_must(native_map.delete_waypoint(name))
      end)
      if not ok or not result then
        local _, err, printed = store_write_result(false, ok and batch_err or result)
        if not printed then
          print("[mapper] Waypoint '" .. name .. "' was not removed: " .. err)
        end
        return false
      end
      advance_store_version()
      store_write_result(true)
    end
    map.waypoints[name] = nil
    save_map()
    print("[mapper] Waypoint '" .. name .. "' removed")
    return true
  end
  return false
end

function M.get_waypoint(name)
  local rid = map.waypoints[name]
  if rid then
    return map.rooms[rid]
  end
  return nil
end

function M.list_waypoints()
  local result = {}
  for name, rid in pairs(map.waypoints) do
    local room = map.rooms[rid]
    table.insert(result, {
      name = name,
      room_id = rid,
      room_name = room and room.name or "Unknown",
      layer = room and room.layer or "unknown",
    })
  end
  table.sort(result, function(a, b) return a.name < b.name end)
  return result
end

-- Room info
function M.current_room()
  if map.current_room_id then
    return map.rooms[map.current_room_id]
  end
  return nil
end

function M.get_room(id)
  return map.rooms[id]
end

function M.get_rooms()
  return map.rooms
end

-- Get freshness of a room (0.0 = very old, 1.0 = just seen)
-- age_thresholds: { fresh = seconds, stale = seconds, old = seconds }
-- Returns: freshness (0.0-1.0), age_seconds
function M.get_freshness(room_id, age_thresholds)
  age_thresholds = age_thresholds or { fresh = 300, stale = 3600, old = 86400 }
  local room = map.rooms[room_id]
  if not room or not room.last_seen or room.last_seen == 0 then
    return 0.0, math.huge
  end

  local now = lera.time()
  local age = now - room.last_seen

  if age <= age_thresholds.fresh then
    -- Fresh: 1.0 to 0.7
    return 1.0 - (age / age_thresholds.fresh) * 0.3, age
  elseif age <= age_thresholds.stale then
    -- Stale: 0.7 to 0.4
    local t = (age - age_thresholds.fresh) / (age_thresholds.stale - age_thresholds.fresh)
    return 0.7 - t * 0.3, age
  elseif age <= age_thresholds.old then
    -- Old: 0.4 to 0.1
    local t = (age - age_thresholds.stale) / (age_thresholds.old - age_thresholds.stale)
    return 0.4 - t * 0.3, age
  else
    -- Ancient: 0.1
    return 0.1, age
  end
end

function M.get_layer()
  return map.current_layer
end

-- Native-store surface used by mapview. The monotonic version changes after
-- every mapper write; map.stats() has counts but no mutation revision, and a
-- count-only cache key would miss coordinate, exit and freshness updates.
function M.store_available()
  return native_map ~= nil
end

function M.store_version()
  return store_write_version
end

function M.store_viewport(room_id, half_x, half_y)
  if not native_map then return nil end
  local ext_id = tostring(room_id)
  local store_id = store_id_by_ext[ext_id]
  if not store_id then
    local ok, value, err = pcall(native_map.room_by_ext, ext_id)
    if not ok or (value == nil and err ~= nil) then
      last_store_error = tostring(ok and err or value or "native map operation failed")
      return nil
    end
    store_id = value
  end
  if not store_id then return nil end
  local get_ok, current, get_err = pcall(native_map.get_room, store_id)
  if not get_ok or (current == nil and get_err ~= nil) then
    last_store_error = tostring(get_ok and get_err or current or "native map operation failed")
    return nil
  end
  if not current or current.x == nil or current.y == nil or current.z == nil then return nil end
  half_x = math.max(0, math.floor(tonumber(half_x) or 0))
  half_y = math.max(0, math.floor(tonumber(half_y) or 0))
  -- Cardinal paths can need half_x + half_y hops to reach a viewport corner.
  -- Bound pathological pane sizes while remaining generous for normal panes.
  local steps = math.min(half_x + half_y, 128)
  local query_ok, result, query_err = pcall(native_map.neighbourhood, store_id, steps,
    { both_ways = true, max_rooms = 2000 })
  if not query_ok or (result == nil and query_err ~= nil) then
    last_store_error = tostring(query_ok and query_err or result or "native map operation failed")
    return nil
  end
  if not result then return nil end
  local rooms = {}
  for _, room in ipairs(result.rooms or {}) do
    if room.area == current.area and room.z == current.z
        and room.x ~= nil and room.y ~= nil
        and room.x >= current.x - half_x and room.x <= current.x + half_x
        and room.y >= current.y - half_y and room.y <= current.y + half_y then
      rooms[#rooms + 1] = room
    end
  end
  -- A truncated neighbourhood is still the nearest connected prefix and is
  -- safe to render; the overlay deliberately does not surface the flag.
  return { current = current, rooms = rooms, truncated = result.truncated }
end

-- Find rooms by name
function M.find(name_pattern)
  local results = {}
  local pattern = name_pattern:lower()
  for id, room in pairs(map.rooms) do
    if room.name:lower():find(pattern, 1, true) then
      table.insert(results, room)
    end
  end
  return results
end

-- Mark current room as virtual (unmappable)
function M.mark_virtual(room_id)
  room_id = room_id or map.current_room_id
  local room = map.rooms[room_id]
  if room then
    room.virtual = true
    if native_map and not write_room_to_store(room) then
      room.virtual = false
      return false
    end
    save_map()
    print("[mapper] Marked as virtual: " .. room.name)
    return true
  end
  return false
end

-- Clear virtual flag
function M.unmark_virtual(room_id)
  room_id = room_id or map.current_room_id
  local room = map.rooms[room_id]
  if room then
    room.virtual = false
    if native_map and not write_room_to_store(room) then
      room.virtual = true
      return false
    end
    save_map()
    return true
  end
  return false
end

-- Clear all map data
function M.clear()
  if native_map then
    local ids = {}
    for id in pairs(owned_store_ids) do
      ids[#ids + 1] = { id = id, ext_id = store_ext_by_id[id] }
    end
    local owned_ext_ids = {}
    for ext_id in pairs(owned_store_exts) do owned_ext_ids[#owned_ext_ids + 1] = ext_id end
    local waypoint_names = {}
    for name in pairs(map.waypoints) do waypoint_names[#waypoint_names + 1] = name end
    local ok, result, batch_err = pcall(native_map.batch, function()
      for _, name in ipairs(waypoint_names) do
        store_must(native_map.delete_waypoint(name))
      end
      local deleted = {}
      local function delete_owned(id, expected_ext)
        if deleted[id] or not expected_ext then return end
        local stored, get_err = native_map.get_room(id)
        if not stored then
          if get_err then error(get_err, 0) end
          return
        end
        -- Numeric row IDs are not stable ownership tokens in a shared store.
        -- Validate both the external identity and mapper user_data before delete.
        if stored.ext_id == expected_ext and store_room_owned(stored) then
          store_must(native_map.delete_room(id))
          deleted[id] = true
        end
      end
      for _, ext_id in ipairs(owned_ext_ids) do
        local id, lookup_err = native_map.room_by_ext(ext_id)
        if id then delete_owned(id, ext_id)
        elseif lookup_err then error(lookup_err, 0) end
      end
      for _, entry in ipairs(ids) do
        delete_owned(entry.id, entry.ext_id)
      end
      -- Removing the first page exposes later area-less owned rooms to find().
      -- Repeat until the capped query contains no more mapper-owned records.
      while true do
        local found, find_err = native_map.find({ limit = 500 })
        store_must(found, find_err)
        local discovered = {}
        for _, entry in ipairs(found) do
          local stored, get_err = native_map.get_room(entry.id)
          if stored and store_room_owned(stored) and stored.ext_id then
            discovered[#discovered + 1] = { id = entry.id, ext_id = stored.ext_id }
          elseif not stored and get_err then
            error(get_err, 0)
          end
        end
        if #discovered == 0 then break end
        for _, entry in ipairs(discovered) do delete_owned(entry.id, entry.ext_id) end
      end
      store_must(native_map.meta_set(OWNED_ROOMS_META, nil))
      -- Remove the short-lived numeric-row ownership format used by early
      -- development builds; row IDs are unsafe ownership tokens.
      store_must(native_map.meta_set("plugin.mapper.owned_room_ids", nil))
      store_must(native_map.meta_set("legacy.current_layer", nil))
      store_must(native_map.meta_set("legacy_layers", nil))
      -- Keep the one-time check completed: otherwise the untouched old
      -- mapper.json would silently repopulate the map on the next load.
      store_must(native_map.meta_set("plugin.mapper.legacy_imported", "1"))
      return true
    end)
    if not ok or not result then
      store_write_result(false, ok and batch_err or result)
      return false
    end
    advance_store_version()
    store_write_result(true)
    store_id_by_ext, store_ext_by_id = {}, {}
    store_flags_by_ext, owned_store_ids = {}, {}
    owned_store_exts, persisted_owned_store_exts = {}, {}
    layer_z = {}
  end
  map.rooms = {}
  map.current_room_id = nil
  map.current_layer = "default"
  map.waypoints = {}
  save_map()
  print("[mapper] Map cleared")
  return true
end

-- Export/stats
function M.export()
  return {
    rooms = map.rooms,
    current_room_id = map.current_room_id,
    current_layer = map.current_layer,
    waypoints = map.waypoints,
  }
end

function M.stats()
  local room_count = 0
  local connection_count = 0
  local virtual_count = 0
  local layers = {}

  for id, room in pairs(map.rooms) do
    room_count = room_count + 1
    if room.virtual then virtual_count = virtual_count + 1 end
    layers[room.layer] = (layers[room.layer] or 0) + 1
    for _, _ in pairs(room.connections) do
      connection_count = connection_count + 1
    end
  end

  local waypoint_count = 0
  for _ in pairs(map.waypoints) do
    waypoint_count = waypoint_count + 1
  end

  local layer_list = {}
  for layer, count in pairs(layers) do
    table.insert(layer_list, { name = layer, rooms = count })
  end

  return {
    rooms = room_count,
    connections = connection_count,
    virtual_rooms = virtual_count,
    waypoints = waypoint_count,
    layers = layer_list,
    current_layer = map.current_layer,
    current_room_id = map.current_room_id,
    mapping_mode = true,
    store_error = last_store_error,
  }
end

-- Force save
function M.save()
  save_map()
  print("[mapper] Saved")
end

--------------------------------------------------------------------------------
-- Command
--------------------------------------------------------------------------------

local function register_command()
  if not command then return end
  -- The registry installs "^/map(?:\s+(.*))?$", which does not match /mapview
  -- or /mapper: those have no space after "/map".
  local id, err = command.register({
    name = "/map",
    usage = "/map [start|stop|status|resync|wp <name>|wps|delwp <name>|stats|find <name>|clear]",
    summary = "Room mapping and waypoints",
    description = "Learns room connections while mapping is on, tracks the "
      .. "current room, and stores named waypoints to walk back to. 'resync' "
      .. "recovers after moving faster than the mapper could follow.",
    accepts_args = true,
    handler = function(args)
      local words = {}
      for word in tostring(args or ""):gmatch("%S+") do
        words[#words + 1] = word
      end
      handle_map_command(words)
    end,
  })
  if id then
    command_id = id
  else
    print("[mapper] command registration failed: " .. tostring(err))
  end
end

local function unregister_command()
  -- The loader drops a plugin's commands on unload; unregistering here keeps a
  -- manual reload from colliding with its own leftover record.
  if command and command_id then
    pcall(command.unregister, command_id)
    command_id = nil
  end
end

--------------------------------------------------------------------------------
-- Plugin lifecycle
--------------------------------------------------------------------------------

function M.on_load()
  load_map()

  -- Register roominfo callback: it is the sole GMCP Room.* subscriber.
  local roominfo = plugin.get("roominfo")
  if roominfo and roominfo.on_room_change then
    roominfo_callback_id = roominfo.on_room_change(on_roominfo_change)
  end

  register_command()

  -- Seed from roominfo's current state. Room.Info fires on room entry only, so
  -- a mapper loaded (or reloaded) mid-session would otherwise have no current
  -- room until the player next moved -- and mapview's correlation, which starts
  -- from the current room, would colour nothing while the player stood still.
  if roominfo and roominfo.is_synced and roominfo.is_synced() then
    on_roominfo_change(roominfo.room and roominfo.room() or nil, nil)
  end

  local stats = M.stats()
  local persist_note = has_store and "" or " (no persistence)"
  print("[mapper] Loaded: " .. stats.rooms .. " rooms, " .. stats.waypoints .. " waypoints" .. persist_note)
end

function M.on_unload()
  local saved_legacy = native_map == nil
  save_map()

  -- Unregister roominfo callback
  if roominfo_callback_id then
    local roominfo = plugin.get("roominfo")
    if roominfo and roominfo.off_room_change then
      roominfo.off_room_change(roominfo_callback_id)
    end
    roominfo_callback_id = nil
  end

  unregister_command()

  print(saved_legacy and "[mapper] Saved and unloaded" or "[mapper] Unloaded")
end

return M
