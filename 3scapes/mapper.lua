-- Mapper Plugin for Lera
-- Tracks rooms via GMCP Room.Info and renders a minimal ASCII map.
-- New Lera builds enqueue owned room changes through the native map module;
-- older builds keep the legacy mapper.json behavior unchanged.
-- The first native load imports mapper.json without deleting it and records a
-- completion marker in map metadata. Native persistence requires the Map API
-- merged through lundmark/lera#140 and its async writer follow-up #141.
-- Travel, locks, and weights use Mapper v2 Phase 2 from lundmark/lera#145;
-- older clients retain mapping and waypoints and report that travel is absent.

local M = {}
M.name = "mapper"
M.version = "1.0"
M.priority = 60

local MAP_STORE_UNAVAILABLE = "map store unavailable (needs a Lera build with "
  .. "the native map module); using legacy mapper.json"
local PATHFINDING_UNAVAILABLE = "pathfinding needs a Lera build with map.path "
  .. "(Mapper v2 phase 2)"
local MAP_EDIT_UNAVAILABLE = "locks and weights need a Lera build with Mapper v2 phase 2"

-- The global can appear after this module is required. Resolve it at lifecycle
-- and use boundaries instead of permanently capturing the load-time value.
local native_map
local failed_native_map
local native_map_resolution_attempted = false
local function resolve_native_map()
  local candidate = type(rawget(_G, "map")) == "table" and rawget(_G, "map") or nil
  if not candidate and not native_map_resolution_attempted then
    native_map_resolution_attempted = true
    local ok, mod = pcall(require, "map")
    if ok and type(mod) == "table" then candidate = mod end
  end
  if candidate and (type(candidate.upsert_room) ~= "function"
      or type(candidate.neighbourhood) ~= "function") then
    candidate = nil
  end
  if candidate == failed_native_map then candidate = nil end
  native_map = candidate
  return native_map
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
local stored_room_by_ext = {}
local owned_store_ids = {}
local owned_store_exts = {}
local persisted_owned_store_exts = {}
local OWNED_ROOMS_META = "plugin.mapper.owned_room_ext_ids"
local LEGACY_SHARED_ID_ROOMS_META = "plugin.mapper.shared_id_rooms"
local SHARED_ID_ROOMS_META_PREFIX = LEGACY_SHARED_ID_ROOMS_META .. "."
local UNKNOWN_CHARACTER_KEY = "unknown-character"
local shared_id_rooms = {}
local active_character_key = nil
local unknown_character_hint_printed = false
local legacy_shared_id_rooms_by_character = {}
local legacy_profile_shared_id_rooms = nil
local legacy_all_rooms = {}
local last_room_snapshot = nil
local shared_id_candidate_id = nil
local shared_id_candidate_frames = 0
-- Survives a plugin module reload so mapview cannot reuse a cache entry from a
-- previous mapper instance whose write counter happened to have the same value.
local store_write_version = (tonumber(rawget(_G, "__mapper_store_write_version")) or 0) + 1
rawset(_G, "__mapper_store_write_version", store_write_version)
local store_failure_reported = {}
local store_errors = {}
local last_store_error = nil
local store_unavailable_message = MAP_STORE_UNAVAILABLE
local layer_z = {}
local undo_stack = {}
local redo_stack = {}
local suppress_undo = false
local UNDO_LIMIT = 50
local AUTOSAVE_DELAY_MS = 5000
local autosave_timer = nil
local json_dirty = false

local command_id = nil
local roominfo_callback_id = nil
local roominfo_callback_kind = nil
local roominfo_move_callback_id = nil
local move_observed = false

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

local position_offsets = {
  n = {0, -1, 0}, s = {0, 1, 0}, e = {1, 0, 0}, w = {-1, 0, 0},
  ne = {1, -1, 0}, nw = {-1, -1, 0}, se = {1, 1, 0}, sw = {-1, 1, 0},
  u = {0, 0, 1}, d = {0, 0, -1},
}

-- Normalize long direction names to short form
local dir_short = {
  north = "n", south = "s", east = "e", west = "w",
  northeast = "ne", northwest = "nw", southeast = "se", southwest = "sw",
  up = "u", down = "d",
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

local function layer_for_z(area, z)
  local key = area_key(area)
  local layers = layer_z[key]
  if not layers then
    layers = { default = 0 }
    layer_z[key] = layers
  end
  for name, value in pairs(layers) do
    if value == z then return name end
  end
  local name = z == 0 and "default" or ("z_" .. tostring(z))
  local suffix = 2
  while layers[name] ~= nil and layers[name] ~= z do
    name = "z_" .. tostring(z) .. "_" .. suffix
    suffix = suffix + 1
  end
  layers[name] = z
  return name
end

local function virtual_flags(flags, virtual)
  flags = tonumber(flags) or 0
  local flag = native_map and native_map.FLAG_VIRTUAL or 1
  -- LuaJIT bit operations coerce through signed 32-bit integers. Map flags are
  -- wider, so touch only this power-of-two bit with exact arithmetic and leave
  -- every higher bit unchanged.
  local span = flag * 2
  local present = flags % span >= flag
  if virtual and not present then return flags + flag end
  if not virtual and present then return flags - flag end
  return flags
end

local function store_must(value, err)
  if value == nil then error(err or "native map operation failed", 0) end
  return value
end

local function store_write_result(path, ok, err)
  if ok then
    store_failure_reported[path] = false
    return true
  end
  err = tostring(err or "native map operation failed")
  last_store_error = err
  store_errors[path] = err
  local printed = false
  if not store_failure_reported[path] then
    print("[mapper] map store write failed: " .. err)
    store_failure_reported[path] = true
    printed = true
  end
  return false, err, printed
end

local function poll_async_writer_error()
  if not native_map or type(native_map.last_error) ~= "function" then return end
  local ok, err = pcall(native_map.last_error)
  if not ok then err = err or "map.last_error failed" end
  if err then
    err = tostring(err)
    last_store_error = err
    store_errors.async_writer = err
  end
end

local function copy_table(value, seen)
  if type(value) ~= "table" then return value end
  seen = seen or {}
  if seen[value] then return seen[value] end
  local result = {}
  seen[value] = result
  for key, item in pairs(value) do
    result[copy_table(key, seen)] = copy_table(item, seen)
  end
  return result
end

local function normalized_character_name(value)
  if type(value) ~= "string" then return nil end
  value = value:gsub("^%s+", ""):gsub("%s+$", ""):lower()
  if value == "" then return nil end
  return value
end

local function current_character_key()
  local autologin = plugin and plugin.get and plugin.get("autologin") or nil
  if autologin and type(autologin.username) == "function" then
    local ok, value = pcall(autologin.username)
    local name = ok and normalized_character_name(value) or nil
    if name then return name end
  end
  return UNKNOWN_CHARACTER_KEY
end

local function encoded_character_key(key)
  return (key:gsub("[^%w_.-]", function(char)
    return string.format("%%%02X", string.byte(char))
  end))
end

local function shared_id_meta_key(key)
  return SHARED_ID_ROOMS_META_PREFIX .. encoded_character_key(key)
end

local function tables_equal(a, b, seen)
  if a == b then return true end
  if type(a) ~= type(b) or type(a) ~= "table" then return false end
  seen = seen or {}
  if seen[a] == b then return true end
  seen[a] = b
  for key, value in pairs(a) do
    if not tables_equal(value, b[key], seen) then return false end
  end
  for key in pairs(b) do if a[key] == nil then return false end end
  return true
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

local function restore_id_set(value, target)
  if type(value) ~= "string" then return end
  for token in value:gmatch("[^,]+") do
    local id = tonumber(token)
    if id and id == math.floor(id) and tostring(id) == token then
      target[token] = true
    end
  end
end

local function restore_owned_store_exts(value)
  restore_id_set(value, owned_store_exts)
  restore_id_set(value, persisted_owned_store_exts)
end

local function encoded_id_set(values)
  local ids = {}
  for ext_id in pairs(values) do ids[#ids + 1] = ext_id end
  table.sort(ids, function(a, b) return tonumber(a) < tonumber(b) end)
  return table.concat(ids, ",")
end

local function encoded_owned_store_exts(extra_ext, excluded_ext)
  local seen, ext_ids = {}, {}
  for ext_id in pairs(owned_store_exts) do
    if ext_id ~= excluded_ext and not seen[ext_id] then
      seen[ext_id], ext_ids[#ext_ids + 1] = true, ext_id
    end
  end
  if extra_ext and extra_ext ~= excluded_ext and not seen[extra_ext] then
    ext_ids[#ext_ids + 1] = extra_ext
  end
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

local function manual_exit_user_data(value)
  local user_data = copy_table(value)
  if type(user_data) ~= "table" then user_data = {} end
  if type(user_data.mapper) ~= "table" then user_data.mapper = {} end
  user_data.mapper.manual = true
  return user_data
end

local function is_manual_exit_detail(detail)
  return type(detail) == "table"
    and type(detail.user_data) == "table"
    and type(detail.user_data.mapper) == "table"
    and detail.user_data.mapper.manual == true
end

local function exit_detail_from_store(exit)
  return {
    command = exit.command,
    weight = exit.weight,
    locked = exit.locked,
    door = exit.door,
    user_data = copy_table(exit.user_data),
  }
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
    exit_details = {},
    suppressed_connections = {},
    x = stored.x,
    y = stored.y,
    layer = layer,
    virtual = virtual_flags(stored.flags, true) == (stored.flags or 0),
    flags = stored.flags or 0,
    weight = stored.weight or 1,
    terrain = stored.terrain,
    user_data = copy_table(stored.user_data),
    last_seen = stored.last_seen or 0,
    _store_z = stored.z,
    _store_layer = layer,
  }
  if stored.z ~= nil then remember_layer(stored.area, layer, stored.z) end
  for dir, exit in pairs(stored.exits or {}) do
    room.exits[#room.exits + 1] = dir
    local target_ext = exit.to_ext_id
    if not target_ext and exit.to then target_ext = store_ext_by_id[exit.to] end
    local target = numeric_ext_id(target_ext)
    if target and target ~= id then room.connections[dir] = target end
    room.exit_details[dir] = exit_detail_from_store(exit)
  end
  table.sort(room.exits, dir_before)
  return room
end

local function suppress_shared_rooms_from_working()
  for ext_id in pairs(shared_id_rooms) do
    local id = numeric_ext_id(ext_id)
    if id then map.rooms[id] = nil end
  end
  for _, room in pairs(map.rooms) do
    room.suppressed_connections = room.suppressed_connections or {}
    for dir, destination in pairs(room.connections or {}) do
      if shared_id_rooms[tostring(destination)] then
        room.suppressed_connections[dir] = destination
        room.connections[dir] = nil
      end
    end
  end
  if map.current_room_id and shared_id_rooms[tostring(map.current_room_id)] then
    map.current_room_id = nil
  end
end

local function native_shared_id_set(character_key)
  local scoped_key = shared_id_meta_key(character_key)
  local scoped, scoped_err = native_map.meta_get(scoped_key)
  if scoped == nil and scoped_err ~= nil then error(scoped_err, 0) end
  local old, old_err = native_map.meta_get(LEGACY_SHARED_ID_ROOMS_META)
  if old == nil and old_err ~= nil then error(old_err, 0) end

  local values = {}
  restore_id_set(scoped, values)
  if old ~= nil and character_key ~= UNKNOWN_CHARACTER_KEY then
    restore_id_set(old, values)
    local encoded = encoded_id_set(values)
    store_must(native_map.batch(function()
      store_must(native_map.meta_set(scoped_key, encoded ~= "" and encoded or nil))
      store_must(native_map.meta_set(LEGACY_SHARED_ID_ROOMS_META, nil))
      return true
    end))
  end
  return values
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
  -- find() has no cursor and is capped at 500. The ownership index is the
  -- exhaustive enumeration path for mapper-owned area-less rooms.
  for ext_id in pairs(owned_store_exts) do
    local id, lookup_err = native_map.room_by_ext(ext_id)
    if id and not seen[id] then seen[id], ids[#ids + 1] = true, id
    elseif not id and lookup_err then error(lookup_err, 0) end
  end
  -- Keep the first page as a compatibility seed for pre-index development
  -- databases and shared area-less rooms. Completeness never relies on it:
  -- every indexed mapper room above is resolved individually.
  local found, find_err = native_map.find({ limit = 500 })
  if found == nil and find_err ~= nil then error(find_err, 0) end
  for _, entry in ipairs(found or {}) do
    if not seen[entry.id] then seen[entry.id], ids[#ids + 1] = true, entry.id end
  end
  return ids
end

local function hydrate_from_store(character_key)
  map.rooms, map.waypoints = {}, {}
  store_id_by_ext, store_ext_by_id = {}, {}
  store_flags_by_ext, stored_room_by_ext, owned_store_ids = {}, {}, {}
  owned_store_exts, persisted_owned_store_exts = {}, {}
  shared_id_rooms = native_shared_id_set(character_key)
  active_character_key = character_key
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
        stored_room_by_ext[stored.ext_id] = copy_table(stored)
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
    if room and not shared_id_rooms[tostring(room.id)]
        and not M.is_ignored(room.name) then map.rooms[room.id] = room end
  end
  suppress_shared_rooms_from_working()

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
    local function merge_learned_meta(key, encoded)
      local values = {}
      local existing, existing_err = native_map.meta_get(key)
      if existing == nil and existing_err ~= nil then error(existing_err, 0) end
      restore_id_set(existing, values)
      restore_id_set(encoded, values)
      local merged = encoded_id_set(values)
      store_must(native_map.meta_set(key, merged ~= "" and merged or nil))
    end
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
    if counts and legacy_data then
      for character_key, encoded in pairs(
          type(legacy_data.shared_id_rooms_by_character) == "table"
            and legacy_data.shared_id_rooms_by_character or {}) do
        if type(character_key) == "string" and character_key ~= "" then
          merge_learned_meta(shared_id_meta_key(character_key), encoded)
        end
      end
      if legacy_data.shared_id_rooms ~= nil then
        merge_learned_meta(LEGACY_SHARED_ID_ROOMS_META,
          legacy_data.shared_id_rooms)
      end
    end
    store_must(native_map.meta_set("plugin.mapper.legacy_imported", "1"))
  else
    store_write_result("migration", false, err or "native map operation failed")
    print("[mapper] legacy import failed: "
      .. tostring(err or "native map operation failed") .. "; will retry next load")
  end
end

local function invalidate_cached_store_row(ext_id, store_id)
  stored_room_by_ext[ext_id] = nil
  store_id_by_ext[ext_id] = nil
  store_flags_by_ext[ext_id] = nil
  if store_id then
    store_ext_by_id[store_id] = nil
    owned_store_ids[store_id] = nil
  end
end

-- Numeric SQLite row IDs can be reused after deletion. Every consumer that is
-- about to act on a cached ID must prove that the live row still has the same
-- external identity, then retry the external lookup once after a mismatch.
local function resolve_live_store_room(ext_id)
  local store_id = store_id_by_ext[ext_id]
  if not store_id then
    local lookup_ok, lookup_result, lookup_err = pcall(native_map.room_by_ext, ext_id)
    if not lookup_ok then return nil, nil, lookup_result end
    if lookup_result == nil and lookup_err ~= nil then return nil, nil, lookup_err end
    store_id = lookup_result
  end
  if not store_id then return nil, nil end

  local get_ok, stored, get_err = pcall(native_map.get_room, store_id)
  if not get_ok then return nil, nil, stored end
  if stored == nil and get_err ~= nil then return nil, nil, get_err end
  if not stored or stored.ext_id ~= ext_id then
    invalidate_cached_store_row(ext_id, store_id)
    local lookup_ok, resolved_id, lookup_err = pcall(native_map.room_by_ext, ext_id)
    if not lookup_ok then return nil, nil, resolved_id end
    if resolved_id == nil and lookup_err ~= nil then return nil, nil, lookup_err end
    if not resolved_id then return nil, nil end

    local retry_ok, retry_stored, retry_err = pcall(native_map.get_room, resolved_id)
    if not retry_ok then return nil, nil, retry_stored end
    if retry_stored == nil and retry_err ~= nil then return nil, nil, retry_err end
    if not retry_stored then return nil, nil end
    if retry_stored.ext_id ~= ext_id then
      return nil, nil, "map row external id changed during lookup"
    end
    store_id, stored = resolved_id, retry_stored
  end

  stored_room_by_ext[ext_id] = copy_table(stored)
  store_id_by_ext[ext_id] = store_id
  store_ext_by_id[store_id] = ext_id
  store_flags_by_ext[ext_id] = stored.flags or 0
  return store_id, stored
end

local function room_for_legacy_store(room, previous)
  local stored = copy_table(room)
  stored.connections = stored.connections or {}
  local listed_exits = {}
  for _, dir in ipairs(stored.exits or {}) do
    listed_exits[normalize_dir(dir)] = true
  end
  for dir, destination in pairs(stored.suppressed_connections or {}) do
    stored.connections[dir] = destination
  end
  if previous then
    for dir, destination in pairs(previous.connections or {}) do
      if stored.connections[dir] == nil and listed_exits[dir]
          and shared_id_rooms[tostring(destination)] then
        stored.connections[dir] = destination
      end
    end
  end
  stored.suppressed_connections = nil
  return stored
end

local function write_room_to_store(room, error_path, write_opts)
  error_path = error_path or "room_write"
  if not native_map then
    legacy_all_rooms[room.id] = room_for_legacy_store(room, legacy_all_rooms[room.id])
    return true
  end
  local ext_id = tostring(room.id)
  -- One live row read per existing room entry is intentional. It makes both
  -- ownership and the authoritative exit diff observe other writers, while
  -- remaining constant-cost regardless of the number of exits.
  local store_id, stored, resolve_err = resolve_live_store_room(ext_id)
  if resolve_err then return store_write_result(error_path, false, resolve_err) end
  if not stored then owned_store_exts[ext_id] = nil end
  local flags = stored and stored.flags or store_flags_by_ext[ext_id] or 0
  local store_owned = stored and store_room_owned(stored) or false
  local will_own = store_id == nil or store_owned
  -- The shared native graph is not a claim-by-observation store. Foreign rooms
  -- may update mapper's working state, but no field, position, timestamp or exit.
  if not will_own then
    owned_store_ids[store_id] = nil
    owned_store_exts[ext_id] = nil
    if persisted_owned_store_exts[ext_id] then
      local encoded = encoded_owned_store_exts()
      local ok, result, batch_err = pcall(native_map.batch, function()
        return store_must(native_map.meta_set(OWNED_ROOMS_META,
          encoded ~= "" and encoded or nil))
      end)
      if not ok or not result then
        return store_write_result(error_path, false, ok and batch_err or result)
      end
      mark_ownership_index_persisted()
      advance_store_version()
    end
    return store_write_result(error_path, true)
  end
  local persist_ownership = will_own and not persisted_owned_store_exts[ext_id]
  flags = virtual_flags(flags or 0, room.virtual)
  local z = room._store_z
  if z == nil or room._store_layer ~= (room.layer or "default") then
    z = z_for_layer(room.area, room.layer)
  end

  write_opts = write_opts or {}
  local changed_fields = write_opts.changed_fields or {}
  local user_data = copy_table(stored and stored.user_data or room.user_data or {})
  if type(user_data) ~= "table" then user_data = {} end
  if not stored then
    if type(user_data.mapper) ~= "table" then user_data.mapper = {} end
    user_data.mapper.layer = room.layer or "default"
  else
    local room_data = type(room.user_data) == "table" and room.user_data or {}
    for key in pairs(changed_fields.user_data or {}) do
      user_data[key] = copy_table(room_data[key])
    end
    if changed_fields.mapper or changed_fields.layer then
      local room_mapper = type(room_data.mapper) == "table" and room_data.mapper or {}
      if type(user_data.mapper) ~= "table" then user_data.mapper = {} end
      for key in pairs(changed_fields.mapper or {}) do
        user_data.mapper[key] = copy_table(room_mapper[key])
      end
      if changed_fields.layer then user_data.mapper.layer = room.layer or "default" end
    end
  end
  room.user_data = copy_table(user_data)
  if stored then
    if not changed_fields.weight then room.weight = stored.weight or 1 end
    if not changed_fields.terrain then room.terrain = stored.terrain end
  end

  local fields
  if not stored then
    fields = {
      ext_id = ext_id,
      name = room.name or "Unknown",
      flags = flags,
      first_seen = room.last_seen or lera.time(),
      last_seen = room.last_seen or lera.time(),
      user_data = user_data,
    }
    if room.area then fields.area = room.area end
    if room.terrain ~= nil then fields.terrain = room.terrain end
    if room.weight ~= nil then fields.weight = room.weight end
  else
    local user_data_changed = (changed_fields.user_data or changed_fields.mapper
      or changed_fields.layer) and not tables_equal(stored.user_data or {}, user_data)
    local changed = stored.name ~= (room.name or "Unknown")
      or stored.area ~= room.area
      or (changed_fields.terrain and stored.terrain ~= room.terrain)
      or (changed_fields.weight and stored.weight ~= room.weight)
      or (stored.flags or 0) ~= flags
      or stored.last_seen ~= (room.last_seen or lera.time())
      or user_data_changed
    if changed then
      fields = {
        ext_id = ext_id,
        name = room.name or "Unknown",
        flags = flags,
        last_seen = room.last_seen or lera.time(),
      }
      if user_data_changed then fields.user_data = user_data end
      if changed_fields.terrain and room.terrain ~= nil then fields.terrain = room.terrain
      elseif changed_fields.terrain and stored.terrain ~= nil then
        fields.terrain = native_map.NULL
      end
      if changed_fields.weight and room.weight ~= nil and stored.weight ~= room.weight then
        fields.weight = room.weight
      end
      if room.area ~= nil then fields.area = room.area
      elseif stored.area ~= nil then fields.area = native_map.NULL end
    end
  end

  local positioned = room.x ~= nil and room.y ~= nil
  local position_changed = not stored or stored.x ~= room.x
    or stored.y ~= room.y or (positioned and stored.z ~= z)
    or (not positioned and stored.z ~= nil)
  local existing_exits = stored and stored.exits or {}
  local desired_exits = {}
  for _, dir in ipairs(room.exits or {}) do
    local destination = room.connections[dir]
      or (room.suppressed_connections and room.suppressed_connections[dir])
    desired_exits[dir] = destination and destination ~= room.id
      and tostring(destination) or false
  end
  local remove_dirs, add_dirs = {}, {}
  for dir, existing in pairs(existing_exits) do
    if desired_exits[dir] == nil and not is_manual_exit_detail(existing) then
      remove_dirs[#remove_dirs + 1] = dir
    end
  end
  for dir, target_ext in pairs(desired_exits) do
    local existing = existing_exits[dir]
    local existing_ext = existing and existing.to_ext_id
    if not existing_ext and existing and existing.to then
      existing_ext = store_ext_by_id[existing.to]
    end
    if not existing or (target_ext or false) ~= (existing_ext or false) then
      add_dirs[#add_dirs + 1] = dir
    end
  end
  table.sort(remove_dirs, dir_before)
  table.sort(add_dirs, dir_before)

  if not fields and not position_changed and #remove_dirs == 0
      and #add_dirs == 0 and not persist_ownership then
    room._store_z = positioned and z or nil
    return store_write_result(error_path, true)
  end

  local placed_info
  local ok, result, batch_err = pcall(native_map.batch, function()
    local id = store_id
    if fields then id = store_must(native_map.upsert_room(fields)) end
    if position_changed then
      if not positioned then
        store_must(native_map.clear_position(id))
      elseif write_opts.resolve and type(native_map.place) == "function" then
        local placed, info_or_err = native_map.place(id, room.x or 0, room.y or 0, z,
          write_opts)
        if not placed and info_or_err == "no free position in radius" then
          store_must(native_map.set_position(id, room.x or 0, room.y or 0, z))
          placed_info = { x = room.x or 0, y = room.y or 0, z = z, shifted = false }
        else
          store_must(placed, info_or_err)
          placed_info = info_or_err
        end
      else
        store_must(native_map.set_position(id, room.x or 0, room.y or 0, z))
      end
    end
    for _, dir in ipairs(remove_dirs) do
      store_must(native_map.remove_exit(id, dir))
    end
    for _, dir in ipairs(add_dirs) do
      local fields_for_exit = { to = native_map.NULL }
      if desired_exits[dir] then
        fields_for_exit = { to_ext = desired_exits[dir] }
      end
      local detail = room.exit_details and room.exit_details[dir]
      if detail then
        for _, key in ipairs({"command", "weight", "locked", "door", "user_data"}) do
          if detail[key] ~= nil then fields_for_exit[key] = copy_table(detail[key]) end
        end
      end
      store_must(native_map.add_exit(id, dir, fields_for_exit))
    end
    if persist_ownership then
      store_must(native_map.meta_set(OWNED_ROOMS_META, encoded_owned_store_exts(ext_id)))
    end
    return id
  end)
  if not ok or result == nil then
    return store_write_result(error_path, false, ok and batch_err or result)
  end

  if placed_info then
    room.x, room.y = placed_info.x, placed_info.y
    z = placed_info.z
    room.layer = layer_for_z(room.area, z)
    if room.id == map.current_room_id then map.current_layer = room.layer end
  end

  store_id_by_ext[ext_id] = result
  store_ext_by_id[result] = ext_id
  store_flags_by_ext[ext_id] = flags
  if will_own then
    owned_store_ids[result] = true
    owned_store_exts[ext_id] = true
    if persist_ownership then mark_ownership_index_persisted() end
  end
  room._store_z = positioned and z or nil
  room._store_layer = room.layer or "default"
  stored_room_by_ext[ext_id] = {
    id = result, ext_id = ext_id, name = room.name or "Unknown", area = room.area,
    x = room.x, y = room.y, z = positioned and z or nil, flags = flags,
    weight = changed_fields.weight and room.weight or (stored and stored.weight) or 1,
    terrain = changed_fields.terrain and room.terrain or (stored and stored.terrain),
    last_seen = room.last_seen or lera.time(), user_data = copy_table(user_data), exits = {},
  }
  for dir, target_ext in pairs(desired_exits) do
    stored_room_by_ext[ext_id].exits[dir] = {
      to_ext_id = target_ext or nil,
      to = target_ext and store_id_by_ext[target_ext] or nil,
    }
  end
  advance_store_version()
  store_write_result(error_path, true)
  return true
end

local function sync_legacy_all_rooms()
  for id, room in pairs(map.rooms) do
    legacy_all_rooms[id] = room_for_legacy_store(room, legacy_all_rooms[id])
  end
end

local function save_map(opts)
  if native_map then return true end
  if not has_store then return true end
  opts = opts or {}
  if not opts.skip_sync then sync_legacy_all_rooms() end

  local save_data = {
    rooms = {},
    current_layer = map.current_layer,
    waypoints = map.waypoints,
    shared_id_rooms_by_character = copy_table(legacy_shared_id_rooms_by_character),
  }
  if legacy_profile_shared_id_rooms ~= nil then
    save_data.shared_id_rooms = legacy_profile_shared_id_rooms
  end

  for id, room in pairs(legacy_all_rooms) do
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
      flags = room.flags,
      weight = room.weight,
      terrain = room.terrain,
      user_data = copy_table(room.user_data),
      exit_details = copy_table(room.exit_details),
      last_seen = room.last_seen,
    }
  end

  local ok, err = pcall(function()
    store.set(save_data)
    store.save()
  end)
  if not ok then return false, err end
  json_dirty = false
  return true
end

local function cancel_autosave()
  if autosave_timer ~= nil and type(timer) == "table"
      and type(timer.cancel) == "function" then
    pcall(timer.cancel, autosave_timer)
  end
  autosave_timer = nil
end

local function run_autosave()
  autosave_timer = nil
  if not json_dirty then return end
  local ok, err = save_map()
  if not ok then store_write_result("autosave", false, err) end
end

local function schedule_autosave()
  if native_map then return end
  json_dirty = true
  if type(timer) ~= "table" or type(timer.after) ~= "function" then
    run_autosave()
    return
  end
  cancel_autosave()
  local ok, id = pcall(timer.after, AUTOSAVE_DELAY_MS, run_autosave)
  if ok then autosave_timer = id end
end

local function rebuild_legacy_working()
  map.rooms = {}
  for id, room in pairs(legacy_all_rooms) do
    if not shared_id_rooms[tostring(id)] and not M.is_ignored(room.name) then
      map.rooms[id] = copy_table(room)
    end
  end
  suppress_shared_rooms_from_working()
end

local function load_legacy_data(data, character_key)
  data = type(data) == "table" and data or {}
  legacy_shared_id_rooms_by_character = copy_table(data.shared_id_rooms_by_character or {})
  legacy_profile_shared_id_rooms = data.shared_id_rooms
  local migrated = false
  if legacy_profile_shared_id_rooms ~= nil
      and character_key ~= UNKNOWN_CHARACTER_KEY then
    local merged = {}
    restore_id_set(legacy_shared_id_rooms_by_character[character_key], merged)
    restore_id_set(legacy_profile_shared_id_rooms, merged)
    legacy_shared_id_rooms_by_character[character_key] = encoded_id_set(merged)
    legacy_profile_shared_id_rooms = nil
    migrated = true
  end
  shared_id_rooms = {}
  restore_id_set(legacy_shared_id_rooms_by_character[character_key], shared_id_rooms)
  active_character_key = character_key

  legacy_all_rooms = {}
  for id_str, room in pairs(type(data.rooms) == "table" and data.rooms or {}) do
    local id = tonumber(id_str) or tonumber(room.id)
    if id then
      legacy_all_rooms[id] = {
        id = id,
        name = room.name or "Unknown",
        area = room.area,
        exits = copy_table(room.exits or {}),
        connections = copy_table(room.connections or {}),
        x = room.x,
        y = room.y,
        layer = room.layer or "default",
        virtual = room.virtual or false,
        flags = room.flags or 0,
        weight = room.weight or 1,
        terrain = room.terrain,
        user_data = copy_table(room.user_data),
        exit_details = copy_table(room.exit_details or {}),
        last_seen = room.last_seen or 0,
      }
    end
  end

  map.current_layer = data.current_layer or "default"
  map.waypoints = copy_table(data.waypoints or {})

  local removed = {}
  for id, room in pairs(legacy_all_rooms) do
    if M.is_ignored(room.name) then
      legacy_all_rooms[id] = nil
      removed[id] = true
    end
  end
  for _, room in pairs(legacy_all_rooms) do
    for dir, dest in pairs(room.connections) do
      if dest == room.id or removed[dest] then room.connections[dir] = nil end
    end
  end
  rebuild_legacy_working()
  if migrated then
    local ok, err = save_map({ skip_sync = true })
    if not ok then error(err, 0) end
  end
end

local function load_map()
  resolve_native_map()
  local character_key = current_character_key()
  if native_map then
    -- Opening the native store is lazy. Function presence alone cannot prove
    -- that its database/schema is usable, so force one harmless read first.
    local ok, stats, err = pcall(native_map.stats)
    if ok and stats ~= nil then
      local load_ok, load_err = pcall(function()
        migrate_legacy_store()
        hydrate_from_store(character_key)
      end)
      if load_ok then
        failed_native_map = nil
        return
      end
      ok, stats, err = false, load_err, nil
    end
    local reason = ok and err or stats
    reason = tostring(reason or "native map operation failed")
    store_unavailable_message = "map store unavailable (" .. reason
      .. "); using legacy mapper.json"
    failed_native_map = native_map
    native_map = nil
    print("[mapper] " .. store_unavailable_message)
  end
  if not has_store then return end

  store.load()
  local data = store.get()
  load_legacy_data(data, character_key)
end

local function maybe_activate_native_map()
  if native_map then return true end
  if not resolve_native_map() then return false end
  load_map()
  return native_map ~= nil
end

local function ensure_character_context()
  local character_key = current_character_key()
  if character_key == active_character_key then return true end
  shared_id_candidate_id, shared_id_candidate_frames = nil, 0
  last_room_snapshot = nil
  if native_map then
    local ok, err = pcall(hydrate_from_store, character_key)
    if not ok then
      store_write_result("character_switch", false, err)
      return false
    end
  else
    local saved, save_err = save_map()
    if not saved then
      store_write_result("character_switch", false, save_err)
      return false
    end
    local migrated = false
    if legacy_profile_shared_id_rooms ~= nil
        and character_key ~= UNKNOWN_CHARACTER_KEY then
      local merged = {}
      restore_id_set(legacy_shared_id_rooms_by_character[character_key], merged)
      restore_id_set(legacy_profile_shared_id_rooms, merged)
      legacy_shared_id_rooms_by_character[character_key] = encoded_id_set(merged)
      legacy_profile_shared_id_rooms = nil
      migrated = true
    end
    shared_id_rooms = {}
    restore_id_set(legacy_shared_id_rooms_by_character[character_key], shared_id_rooms)
    active_character_key = character_key
    rebuild_legacy_working()
    if migrated then
      local migrated_saved, migrated_err = save_map({ skip_sync = true })
      if not migrated_saved then
        store_write_result("character_switch", false, migrated_err)
        return false
      end
    end
  end
  undo_stack = {}
  redo_stack = {}
  advance_store_version()
  return true
end

--------------------------------------------------------------------------------
-- Room Processing (fed by roominfo's GMCP Room.Info snapshot)
--------------------------------------------------------------------------------

local function by_gmcp_flag(snapshot)
  if type(snapshot.raw) ~= "table" then return false end
  local value = snapshot.raw.no_explorer
  return value == 1 or value == true
end

local function by_learned_shared_id(snapshot)
  return snapshot.id ~= nil and shared_id_rooms[tostring(snapshot.id)] == true
end

local function by_name_ignore_list(snapshot)
  if type(snapshot.name) ~= "string" then return false end
  local lname = snapshot.name:lower()
  for _, pattern in ipairs(ignore_patterns) do
    if type(pattern) == "string" and lname:find(pattern:lower(), 1, true) then
      return true
    end
  end
  return false
end

local unmappable_checks = {
  by_gmcp_flag,
  by_learned_shared_id,
  by_name_ignore_list,
}

function M.is_unmappable(snapshot)
  if active_character_key and current_character_key() ~= active_character_key then
    ensure_character_context()
  end
  if type(snapshot) ~= "table" then return false end
  if type(snapshot.raw) == "table" and snapshot.raw.no_explorer ~= nil then
    return by_gmcp_flag(snapshot)
  end
  for _, check in ipairs(unmappable_checks) do
    if check(snapshot) then return true end
  end
  return false
end

local function snapshot_signature(snapshot)
  local exits, seen = {}, {}
  for _, dir in ipairs(snapshot.exits or {}) do
    dir = normalize_dir(dir)
    if not seen[dir] then seen[dir], exits[#exits + 1] = true, dir end
  end
  table.sort(exits, dir_before)
  return tostring(snapshot.name or "") .. "\0" .. table.concat(exits, "\0")
end

local function remove_working_room(room_id)
  map.rooms[room_id] = nil
  local suppress = shared_id_rooms[tostring(room_id)] == true
  for _, room in pairs(map.rooms) do
    room.suppressed_connections = room.suppressed_connections or {}
    for dir, destination in pairs(room.connections or {}) do
      if destination == room_id then
        if suppress then room.suppressed_connections[dir] = destination end
        room.connections[dir] = nil
      end
    end
    if not suppress then
      for dir, destination in pairs(room.suppressed_connections) do
        if destination == room_id then room.suppressed_connections[dir] = nil end
      end
    end
  end
  map.current_room_id = nil
end

local function persist_shared_id_rooms()
  local encoded = encoded_id_set(shared_id_rooms)
  if not native_map then
    legacy_shared_id_rooms_by_character[active_character_key] =
      encoded ~= "" and encoded or nil
    local ok, err = save_map({ skip_sync = true })
    if not ok then return store_write_result("virtual_mark", false, err) end
    return store_write_result("virtual_mark", true)
  end
  local key = shared_id_meta_key(active_character_key)
  local ok, result, batch_err = pcall(native_map.batch, function()
    return store_must(native_map.meta_set(key, encoded ~= "" and encoded or nil))
  end)
  if not ok or not result then
    return store_write_result("virtual_mark", false, ok and batch_err or result)
  end
  advance_store_version()
  return store_write_result("virtual_mark", true)
end

local function cleanup_owned_room(cleanup_ext, forget_learned)
  local cleanup = { target_id = nil, target_owned = false, removed_sources = {} }
  local was_learned = forget_learned and shared_id_rooms[cleanup_ext] == true
  local old_legacy_scoped
  if was_learned then
    shared_id_rooms[cleanup_ext] = nil
    if not native_map then
      old_legacy_scoped = legacy_shared_id_rooms_by_character[active_character_key]
      local encoded = encoded_id_set(shared_id_rooms)
      legacy_shared_id_rooms_by_character[active_character_key] =
        encoded ~= "" and encoded or nil
    end
  end

  if not native_map then
    local room_id = numeric_ext_id(cleanup_ext)
    if (not room_id or not legacy_all_rooms[room_id]) and not was_learned then
      return true, cleanup
    end
    local old_all = copy_table(legacy_all_rooms)
    local old_map = copy_table(map.rooms)
    local old_current = map.current_room_id
    if room_id and legacy_all_rooms[room_id] then
      cleanup.target_id, cleanup.target_owned = room_id, true
      legacy_all_rooms[room_id] = nil
      for source_id, room in pairs(legacy_all_rooms) do
        for dir, destination in pairs(room.connections or {}) do
          if destination == room_id then
            room.connections[dir] = nil
            cleanup.removed_sources[#cleanup.removed_sources + 1] = {
              ext_id = tostring(source_id), dir = dir,
            }
          end
        end
      end
      remove_working_room(room_id)
    end
    local saved, save_err = save_map({ skip_sync = true })
    if not saved then
      legacy_all_rooms, map.rooms, map.current_room_id = old_all, old_map, old_current
      if was_learned then
        shared_id_rooms[cleanup_ext] = true
        legacy_shared_id_rooms_by_character[active_character_key] = old_legacy_scoped
      end
      return store_write_result("virtual_mark", false, save_err)
    end
    return store_write_result("virtual_mark", true), cleanup
  end

  local ok, result, batch_err = pcall(native_map.batch, function()
    local removed_edges = {}
    local function record_removed(source_ext, source_id, dir)
      local key = tostring(source_id) .. "\0" .. tostring(dir)
      if removed_edges[key] then return end
      store_must(native_map.remove_exit(source_id, dir))
      removed_edges[key] = true
      cleanup.removed_sources[#cleanup.removed_sources + 1] = {
        ext_id = source_ext, dir = dir,
      }
    end

    local target_id, lookup_err
    target_id, lookup_err = native_map.room_by_ext(cleanup_ext)
    if not target_id and lookup_err then error(lookup_err, 0) end
    cleanup.target_id = target_id
    if target_id then
      local incoming, incoming_err = native_map.incoming(target_id)
      store_must(incoming, incoming_err)
      for _, edge in ipairs(incoming) do
        local source, source_err = native_map.get_room(edge.from)
        if not source and source_err then error(source_err, 0) end
        if source and store_room_owned(source) then
          record_removed(source.ext_id, edge.from, edge.dir)
        end
      end
      local target, target_err = native_map.get_room(target_id)
      if not target and target_err then error(target_err, 0) end
      if target and store_room_owned(target) then
        cleanup.target_owned = true
        store_must(native_map.delete_room(target_id))
      end
    end
    -- incoming() only sees exits resolved to a row. Hydration already caches
    -- every mapper-owned room, so use those cached exit sets to find unresolved
    -- to_ext_id edges without scanning the shared store. Re-read only candidate
    -- sources to validate ownership, row identity and the live destination.
    for source_ext in pairs(owned_store_exts) do
      local cached = stored_room_by_ext[source_ext]
      local candidate_dirs = {}
      for dir, exit in pairs(cached and cached.exits or {}) do
        if exit.to_ext_id == cleanup_ext then
          candidate_dirs[#candidate_dirs + 1] = dir
        end
      end
      if #candidate_dirs > 0 then
        local source_id = store_id_by_ext[source_ext]
        local source, source_err
        if source_id then source, source_err = native_map.get_room(source_id) end
        if source == nil and source_err ~= nil then error(source_err, 0) end
        if source and source.ext_id == source_ext and store_room_owned(source) then
          for _, dir in ipairs(candidate_dirs) do
            local live_exit = source.exits and source.exits[dir]
            local live_ext = live_exit and live_exit.to_ext_id
            if not live_ext and live_exit and live_exit.to then
              live_ext = store_ext_by_id[live_exit.to]
            end
            if live_ext == cleanup_ext then
              record_removed(source_ext, source_id, dir)
            end
          end
        end
      end
    end
    if cleanup.target_owned then
      local owned = encoded_owned_store_exts(nil, cleanup_ext)
      store_must(native_map.meta_set(OWNED_ROOMS_META, owned ~= "" and owned or nil))
    end
    if was_learned then
      local encoded = encoded_id_set(shared_id_rooms)
      store_must(native_map.meta_set(
        shared_id_meta_key(active_character_key),
        encoded ~= "" and encoded or nil))
    end
    return true
  end)
  if not ok or not result then
    if was_learned then shared_id_rooms[cleanup_ext] = true end
    return store_write_result("virtual_mark", false, ok and batch_err or result)
  end
  for _, removed in ipairs(cleanup.removed_sources) do
    local cached = removed.ext_id and stored_room_by_ext[removed.ext_id]
    if cached and cached.exits then cached.exits[removed.dir] = nil end
  end
  if cleanup.target_id or was_learned or #cleanup.removed_sources > 0 then
    advance_store_version()
  end
  store_write_result("virtual_mark", true)
  return true, cleanup
end

local function apply_owned_cleanup(ext_id, cleanup)
  if not cleanup or not cleanup.target_owned then return end
  owned_store_exts[ext_id] = nil
  persisted_owned_store_exts[ext_id] = nil
  stored_room_by_ext[ext_id] = nil
  local store_id = cleanup.target_id or store_id_by_ext[ext_id]
  store_id_by_ext[ext_id] = nil
  store_flags_by_ext[ext_id] = nil
  if store_id then
    owned_store_ids[store_id] = nil
    store_ext_by_id[store_id] = nil
  end
  mark_ownership_index_persisted()
end

local function learn_shared_id(room_id)
  local ext_id = tostring(room_id)
  if shared_id_rooms[ext_id] then
    remove_working_room(room_id)
    return true
  end
  local old_rooms = copy_table(map.rooms)
  local old_current = map.current_room_id
  shared_id_rooms[ext_id] = true
  remove_working_room(room_id)
  local ok = persist_shared_id_rooms()
  if not ok then
    shared_id_rooms[ext_id] = nil
    legacy_shared_id_rooms_by_character[active_character_key] =
      encoded_id_set(shared_id_rooms)
    map.rooms, map.current_room_id = old_rooms, old_current
    return false
  end
  return true
end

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
  stored_room_by_ext[ext_id] = copy_table(stored)
  if store_room_owned(stored) then
    owned_store_ids[store_id] = true
    owned_store_exts[ext_id] = true
  end
  local room = legacy_room_from_store(stored)
  if room and not shared_id_rooms[ext_id]
      and not M.is_ignored(room.name) then map.rooms[room_id] = room end
  return room
end

-- Core room processing logic - called when we detect a room change
local function shared_id_destination_evidence(rid, exits, destinations)
  local listed = 0
  for _, direction in ipairs(exits or {}) do
    listed = listed + 1
    local normalized = normalize_dir(direction)
    local destination = destinations and
      (destinations[direction] ~= nil and destinations[direction]
        or destinations[normalized]) or nil
    if tonumber(destination) ~= rid then return false end
  end
  return listed > 0
end

local function process_room(rid, name, exits, destinations, area, raw)
  maybe_activate_native_map()
  poll_async_writer_error()
  if not rid or rid == 0 then
    if by_gmcp_flag({ raw = raw }) then
      shared_id_candidate_id, shared_id_candidate_frames = nil, 0
      move_observed = false
      map.current_room_id = nil
      last_room_snapshot = {
        id = 0,
        signature = snapshot_signature({ name = name, exits = exits or {} }),
      }
    end
    return
  end
  if not ensure_character_context() then return end
  local moved = move_observed
    or (last_room_snapshot ~= nil and last_room_snapshot.id ~= rid)
  move_observed = false

  local snapshot = {
    id = rid, name = name, area = area, exits = exits or {}, raw = raw,
  }
  local signature = snapshot_signature(snapshot)
  local fallback_allowed = type(raw) ~= "table" or raw.no_explorer == nil
  local shared_id_evidence = fallback_allowed
    and shared_id_destination_evidence(rid, exits, destinations)

  -- Once the server supplies no_explorer it supersedes an old client-side
  -- learn. Restore preserved graph data before mapping this same non-VR frame.
  if not fallback_allowed and not by_gmcp_flag(snapshot)
      and shared_id_rooms[tostring(rid)] then
    if not M.forget_shared_id(rid) then return end
  end

  if M.is_unmappable(snapshot) then
    shared_id_candidate_id, shared_id_candidate_frames = nil, 0
    if by_gmcp_flag(snapshot) then
      local ext_id = tostring(rid)
      local ok, cleanup = cleanup_owned_room(ext_id, true)
      if ok then apply_owned_cleanup(ext_id, cleanup) end
      -- The server flag is authoritative for this frame even if persistence
      -- cleanup failed and rolled back. Never leave it as a positioning anchor
      -- or a pathable working room while the write can be retried later.
      remove_working_room(rid)
    else
      map.current_room_id = nil
    end
    last_room_snapshot = { id = rid, signature = signature }
    return
  end

  local qualifying_shared_move = fallback_allowed and moved and shared_id_evidence
      and last_room_snapshot
      and last_room_snapshot.id == rid
      and last_room_snapshot.signature ~= signature
  local neutral_same_room = fallback_allowed and not moved and last_room_snapshot
      and last_room_snapshot.id == rid
      and last_room_snapshot.signature == signature
  if qualifying_shared_move then
    if shared_id_candidate_id == rid then
      shared_id_candidate_frames = shared_id_candidate_frames + 1
    else
      shared_id_candidate_id, shared_id_candidate_frames = rid, 1
    end
  elseif not neutral_same_room then
    shared_id_candidate_id, shared_id_candidate_frames = nil, 0
  end
  if shared_id_candidate_frames >= 2 then
    learn_shared_id(rid)
    shared_id_candidate_id, shared_id_candidate_frames = nil, 0
    last_room_snapshot = { id = rid, signature = signature }
    return
  end

  -- An ignored area is a separate name rule. As with learned shared IDs, drop
  -- the positioning anchor so the first real room out is not placed from it.
  if by_name_ignore_list(snapshot) then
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
      store_write_result("room_write", false, hydration_err)
      return
    end
  end
  local is_new_room = (room == nil)

  if not room then
    local previous = map.current_room_id and map.rooms[map.current_room_id] or nil
    local initial_x, initial_y = 0, 0
    if previous and (previous.x == nil or previous.y == nil) then
      initial_x, initial_y = nil, nil
    end
    room = {
      id = rid,
      name = name,
      area = area,
      exits = {},
      connections = {},
      exit_details = {},
      suppressed_connections = {},
      x = initial_x,
      y = initial_y,
      layer = map.current_layer,
      virtual = false,
      last_seen = lera.time(),
    }
    map.rooms[rid] = room
  else
    local mapper_data = type(room.user_data) == "table"
      and type(room.user_data.mapper) == "table" and room.user_data.mapper or {}
    room.name = mapper_data.name_override or name
    if mapper_data.area_override ~= nil then room.area = mapper_data.area_override
    elseif area then room.area = area end
    room.last_seen = lera.time()
  end

  -- Manual exits are local graph edits and are deliberately absent from
  -- Room.Info. Keep a copy across the authoritative server-exit rebuild.
  local manual_exits = {}
  for dir, detail in pairs(room.exit_details or {}) do
    if is_manual_exit_detail(detail) then
      manual_exits[dir] = {
        destination = room.connections[dir]
          or (room.suppressed_connections and room.suppressed_connections[dir]),
        detail = copy_table(detail),
      }
    end
  end

  -- Server exits and their destinations come straight from Room.Info. Manual
  -- exits are merged back below, so revisiting a room cannot prune user edits.
  local exit_set = {}
  room.exits = {}
  for _, dir in ipairs(exits or {}) do
    local short = normalize_dir(dir)
    exit_set[short] = true
    table.insert(room.exits, short)
  end
  for dir in pairs(manual_exits) do
    if not exit_set[dir] then
      exit_set[dir] = true
      table.insert(room.exits, dir)
    end
  end
  table.sort(room.exits, dir_before)

  -- Rebuild connections from the snapshot, but delete only what the snapshot
  -- actually contradicts. A destination of 0 means "this exit exists, but the
  -- server could not resolve where it goes right now" -- find_object does not
  -- load an idle room -- so an exit that is still an exit keeps whatever
  -- destination an earlier visit learned. Dropping it would push the graph
  -- towards backward-only edges, which is the one direction mapview's
  -- correlation cannot follow. A direction that has left the exit set entirely
  -- is gone for real, which is what still sheds the invented reverse edges an
  -- older map carries: an invented direction was never an exit.
  local kept, suppressed = {}, {}
  for dir, dest in pairs(room.connections) do
    if exit_set[dir] then
      if shared_id_rooms[tostring(dest)] then suppressed[dir] = dest
      else kept[dir] = dest end
    end
  end
  for dir, dest in pairs(room.suppressed_connections or {}) do
    if exit_set[dir] and shared_id_rooms[tostring(dest)] then
      suppressed[dir] = dest
    end
  end
  room.connections = kept
  room.suppressed_connections = suppressed
  room.exit_details = room.exit_details or {}
  for existing_dir in pairs(room.exit_details) do
    if not exit_set[existing_dir] then room.exit_details[existing_dir] = nil end
  end

  for dir, dest in pairs(destinations or {}) do
    -- A destination of 0 means the server reported the exit but no usable id.
    -- Recording it would point pathfinding at a room that does not exist. A
    -- destination equal to this room's OWN id is equally useless -- a
    -- self-referential edge cannot move you anywhere -- and it is the signature
    -- of an area whose rooms all share one id.
    if dest and dest > 0 and dest ~= rid then
      local short = normalize_dir(dir)
      if shared_id_rooms[tostring(dest)] then
        room.suppressed_connections[short] = dest
        room.connections[short] = nil
      else
        room.connections[short] = dest
        room.suppressed_connections[short] = nil
      end
    end
  end
  for dir, manual in pairs(manual_exits) do
    if manual.destination and manual.destination ~= rid then
      room.connections[dir] = manual.destination
      room.suppressed_connections[dir] = nil
    end
    room.exit_details[dir] = manual.detail
  end

  -- Position the room on first sight, relative to where we came from.
  local previous_id = map.current_room_id
  local placed_relative = false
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
      if dir and is_cardinal(dir) and not room.virtual
          and prev.x ~= nil and prev.y ~= nil then
        local offset = cardinal_offsets[dir]
        room.x = prev.x + offset[1]
        room.y = prev.y + offset[2]
        room.layer = prev.layer
        placed_relative = true
      elseif dir and prev.x ~= nil and prev.y ~= nil then
        room.layer = prev.layer .. "_" .. dir
        room.x = 0
        room.y = 0
        map.current_layer = room.layer
        placed_relative = true
      end
    end
  end

  map.current_room_id = rid

  if room.layer then
    map.current_layer = room.layer
  end

  -- The native store is authoritative and is updated on every Room.Info
  -- change. Newly discovered relative rooms use collision-safe spiral
  -- placement; older native builds retain their set_position behavior.
  write_room_to_store(room, nil,
    placed_relative and { resolve = "spiral" } or nil)
  schedule_autosave()
  last_room_snapshot = { id = rid, signature = signature }
end

--------------------------------------------------------------------------------
-- Command handler (/map commands)
--------------------------------------------------------------------------------

local function room_store_id(room_id)
  if not native_map then return nil, PATHFINDING_UNAVAILABLE end
  local ext_id = tostring(room_id)
  local store_id, _, err = resolve_live_store_room(ext_id)
  if err then return nil, tostring(err) end
  if not store_id then return nil, "room " .. ext_id .. " is not in the native map" end
  return store_id
end

local function route_room_ext_id(store_id)
  local ext_id = store_ext_by_id[store_id]
  if ext_id ~= nil and ext_id ~= "" then return tostring(ext_id) end

  local ok, stored, err = pcall(native_map.get_room, store_id)
  if not ok then return nil, tostring(stored) end
  if stored == nil and err ~= nil then return nil, tostring(err) end
  if not stored or stored.ext_id == nil or stored.ext_id == "" then
    return nil, "route crosses map room " .. tostring(store_id)
      .. " with no external id"
  end
  ext_id = tostring(stored.ext_id)
  store_ext_by_id[store_id] = ext_id
  return ext_id
end

-- A native route may still cross rows deliberately omitted from mapper's
-- working graph. This includes learned shared-id VR rooms, name-ignored rooms,
-- and authoritative no_explorer rooms whose shared-store row is foreign and
-- therefore cannot be deleted. Never hand such a route to speedwalk.
local function validate_route_rooms(route)
  if type(route.rooms) ~= "table" or #route.rooms == 0 then
    return nil, "native route did not include its room sequence"
  end
  for _, store_id in ipairs(route.rooms) do
    local ext_id, ext_err = route_room_ext_id(store_id)
    if not ext_id then return nil, ext_err end
    if shared_id_rooms[ext_id] then
      return nil, "route crosses suppressed shared-id VR room " .. ext_id
    end
    local room_id = numeric_ext_id(ext_id)
    if not room_id or not map.rooms[room_id] then
      return nil, "route crosses unavailable room " .. ext_id
    end
  end
  return true
end

local function native_route(from_store, to_store, opts)
  local ok, route, err = pcall(native_map.path, from_store, to_store, opts)
  if not ok then return nil, tostring(route) end
  if not route then
    if err then return nil, tostring(err) end
    return nil, "no route (unreachable or over path limits)"
  end
  local valid, validation_err = validate_route_rooms(route)
  if not valid then return nil, validation_err end
  return route
end

-- Find a native lowest-cost route between two mapper/GMCP room IDs.  Native
-- row IDs never escape this boundary: every call revalidates the external ID,
-- because SQLite row IDs can be reused after a deletion.
function M.path(from_room_id, to_room_id, opts)
  ensure_character_context()
  maybe_activate_native_map()
  if not native_map or type(native_map.path) ~= "function" then
    return nil, PATHFINDING_UNAVAILABLE
  end

  local from = tonumber(from_room_id)
  local to = tonumber(to_room_id)
  if not from or from <= 0 or from ~= math.floor(from)
      or not to or to <= 0 or to ~= math.floor(to) then
    return nil, "room ids must be positive integers"
  end
  if shared_id_rooms[tostring(from)] or shared_id_rooms[tostring(to)] then
    return nil, "route includes a suppressed shared-id VR room"
  end
  if not map.rooms[from] then
    local _, hydration_err = hydrate_room_by_ext(from)
    if hydration_err then return nil, tostring(hydration_err) end
  end
  if not map.rooms[to] then
    local _, hydration_err = hydrate_room_by_ext(to)
    if hydration_err then return nil, tostring(hydration_err) end
  end
  if not map.rooms[from] then return nil, "start room is unknown" end
  if not map.rooms[to] then return nil, "destination room is unknown" end

  local from_store, from_err = room_store_id(from)
  if not from_store then return nil, from_err end
  local to_store, to_err = room_store_id(to)
  if not to_store then return nil, to_err end

  return native_route(from_store, to_store, opts)
end

local function sorted_room_matches(matches)
  table.sort(matches, function(a, b)
    if a.id ~= b.id then return a.id < b.id end
    return (a.name or "") < (b.name or "")
  end)
  return matches
end

local function resolve_waypoint(name)
  local lower = name:lower()
  local candidates = {}
  for waypoint, room_id in pairs(map.waypoints) do
    if waypoint:lower() == lower then
      candidates[#candidates + 1] = { name = waypoint, room_id = room_id }
    end
  end
  table.sort(candidates, function(a, b) return a.name < b.name end)
  if #candidates == 0 then return nil end
  for _, candidate in ipairs(candidates) do
    if candidate.name == name then return candidate.room_id, candidate.name end
  end
  return candidates[1].room_id, candidates[1].name
end

local function resolve_target(target)
  if type(target) ~= "string" then return nil, "target is required" end
  target = target:match("^%s*(.-)%s*$")
  if target == "" then return nil, "target is required" end

  -- Waypoints intentionally win over numeric IDs and room names.
  local waypoint_id, waypoint_name = resolve_waypoint(target)
  if waypoint_id then
    if shared_id_rooms[tostring(waypoint_id)] then
      return nil, "waypoint '" .. waypoint_name .. "' points to a suppressed shared-id VR room"
    end
    local waypoint_room = map.rooms[waypoint_id]
    if not waypoint_room then
      local _, hydration_err = hydrate_room_by_ext(waypoint_id)
      if hydration_err then
        return nil, "waypoint '" .. waypoint_name .. "' could not be loaded: "
          .. tostring(hydration_err)
      end
      waypoint_room = map.rooms[waypoint_id]
    end
    if not waypoint_room then
      return nil, "waypoint '" .. waypoint_name .. "' points to an unavailable room"
    end
    return waypoint_room
  end

  if target:match("^%d+$") then
    local room_id = tonumber(target)
    if not room_id or room_id <= 0 or room_id ~= math.floor(room_id) then
      return nil, "invalid room id '" .. target .. "'"
    end
    if shared_id_rooms[tostring(room_id)] then
      return nil, "room " .. target .. " is a suppressed shared-id VR room"
    end
    local room = map.rooms[room_id]
    if not room then
      local _, hydration_err = hydrate_room_by_ext(room_id)
      if hydration_err then return nil, tostring(hydration_err) end
      room = map.rooms[room_id]
    end
    if not room then return nil, "unknown room id " .. target end
    return room
  end

  local matches = sorted_room_matches(M.find(target))
  if #matches == 0 then return nil, "unknown target '" .. target .. "'" end
  local exact = {}
  local lower = target:lower()
  for _, room in ipairs(matches) do
    if room.name:lower() == lower then exact[#exact + 1] = room end
  end
  if #exact == 1 then return exact[1] end
  if #matches == 1 then return matches[1] end
  return nil, "target name is ambiguous", matches
end

-- Resolve a waypoint, GMCP/external room ID, or room name and route from the
-- current room.  Ambiguity is returned as the third value for UI callers.
function M.find_path(target, opts)
  ensure_character_context()
  if not map.current_room_id or not map.rooms[map.current_room_id] then
    return nil, "no current room"
  end
  local destination, err, matches = resolve_target(target)
  if not destination then return nil, err, matches end
  local route, route_err = M.path(map.current_room_id, destination.id, opts)
  if not route then return nil, route_err end
  return route, destination
end

local function area_label(room)
  local area = room.area or "unknown area"
  local layer = room.layer or "unknown"
  if layer ~= "default" then return area .. ", layer " .. layer end
  return area
end

local function print_room_matches(matches)
  print("[mapper] Several rooms match; choose a room id:")
  for i, room in ipairs(matches) do
    if i > 10 then
      print("  ... and " .. (#matches - 10) .. " more")
      break
    end
    print(string.format("  %d. id=%d  %s  [%s]", i, room.id,
      room.name, area_label(room)))
  end
  print("[mapper] Use /map go <id> to choose the destination")
end

local function print_route(route)
  local commands = {}
  for _, step in ipairs(route.steps or {}) do
    commands[#commands + 1] = type(step) == "table"
      and (step.command or step.dir) or step
  end
  print("[mapper] Route: " .. table.concat(commands, " "))
end

local function route_commands(route)
  local commands = {}
  for _, step in ipairs(route.steps or {}) do
    local command_text = type(step) == "table" and (step.command or step.dir) or step
    if type(command_text) ~= "string" or command_text == "" then
      return nil, "route contains an invalid step"
    end
    commands[#commands + 1] = command_text
  end
  return commands
end

local function start_route(route)
  local commands, command_err = route_commands(route)
  if not commands then return nil, command_err end
  if #commands == 0 then return true end
  local speedwalk = plugin and plugin.get and plugin.get("speedwalk") or nil
  if not speedwalk or type(speedwalk.run_commands) ~= "function" then
    return nil, "speedwalk is not loaded"
  end
  local ok, err = speedwalk.run_commands(commands, { source = "mapper" })
  if not ok then return nil, tostring(err or "speedwalk refused the route") end
  return true
end

function M.walk_to_room(room_id, opts)
  local destination = tonumber(room_id)
  if not destination or destination <= 0 or destination ~= math.floor(destination) then
    return nil, "destination room id must be a positive integer"
  end
  if not map.current_room_id then return nil, "no current room" end
  local route, err = M.path(map.current_room_id, destination, opts or { avoid_locked = true })
  if not route then return nil, err end
  local ok, walk_err = start_route(route)
  if not ok then return nil, walk_err end
  return true, route
end

M.go_to_room = M.walk_to_room

function M.go(target, opts)
  local route, destination, matches = M.find_path(tostring(target or ""),
    opts or { avoid_locked = true })
  if not route then return nil, destination, matches end
  local ok, err = start_route(route)
  if not ok then return nil, err end
  return true, route, destination
end

--------------------------------------------------------------------------------
-- Phase 3 map editing
--------------------------------------------------------------------------------

local edit_reverse_dirs = {
  n = "s", s = "n", north = "south", south = "north",
  ne = "sw", sw = "ne", northeast = "southwest", southwest = "northeast",
  e = "w", w = "e", east = "west", west = "east",
  se = "nw", nw = "se", southeast = "northwest", northwest = "southeast",
  u = "d", d = "u", up = "down", down = "up", ["in"] = "out", out = "in",
}

local function valid_room_id(value)
  local id = tonumber(value)
  if not id or id <= 0 or id ~= math.floor(id) then return nil end
  return id
end

local function edit_room(value)
  local id = valid_room_id(value or map.current_room_id)
  if not id then return nil, "room id must be a positive integer" end
  local room = map.rooms[id]
  if not room and native_map then
    local hydration_err
    room, hydration_err = hydrate_room_by_ext(id)
    if hydration_err then return nil, tostring(hydration_err) end
  end
  if not room then return nil, "unknown room " .. tostring(id) end
  return room
end

local function push_undo(label, revert, apply)
  if suppress_undo then return end
  undo_stack[#undo_stack + 1] = { label = label, revert = revert, apply = apply }
  if #undo_stack > UNDO_LIMIT then table.remove(undo_stack, 1) end
  redo_stack = {}
end

local function room_edit_snapshot(room)
  return {
    name = room.name, area = room.area, terrain = room.terrain,
    user_data = copy_table(room.user_data), flags = room.flags,
    weight = room.weight, virtual = room.virtual, last_seen = room.last_seen,
    x = room.x, y = room.y, layer = room.layer,
    store_z = room._store_z, store_layer = room._store_layer,
    exits = copy_table(room.exits or {}),
    connections = copy_table(room.connections or {}),
    suppressed_connections = copy_table(room.suppressed_connections or {}),
    exit_details = copy_table(room.exit_details or {}),
  }
end

local function restore_room_edit(room, snapshot)
  room.name, room.area, room.terrain = snapshot.name, snapshot.area, snapshot.terrain
  room.user_data, room.flags = copy_table(snapshot.user_data), snapshot.flags
  room.weight, room.virtual, room.last_seen = snapshot.weight,
    snapshot.virtual, snapshot.last_seen
  room.x, room.y, room.layer = snapshot.x, snapshot.y, snapshot.layer
  room._store_z, room._store_layer = snapshot.store_z, snapshot.store_layer
  room.exits = copy_table(snapshot.exits)
  room.connections = copy_table(snapshot.connections)
  room.suppressed_connections = copy_table(snapshot.suppressed_connections)
  room.exit_details = copy_table(snapshot.exit_details)
  if room.id == map.current_room_id then map.current_layer = room.layer or "default" end
end

local function sync_legacy_room(room)
  legacy_all_rooms[room.id] = room_for_legacy_store(room, legacy_all_rooms[room.id])
  return true
end

local refresh_stored_room

local function apply_room_snapshot(room, snapshot, position_only, changed_fields)
  if native_map then
    local store_id, _, resolve_err = resolve_live_store_room(tostring(room.id))
    if resolve_err then return nil, tostring(resolve_err) end
    if not store_id then return nil, "room is not in the native map" end
    if position_only then
      local called, result, err
      local positioned = snapshot.x ~= nil and snapshot.y ~= nil
      local restored_z = snapshot.store_z
      if positioned and restored_z == nil then
        restored_z = z_for_layer(snapshot.area, snapshot.layer)
      end
      if not positioned then
        if type(native_map.clear_position) ~= "function" then
          return nil, "map.clear_position is unavailable"
        end
        called, result, err = pcall(native_map.clear_position, store_id)
      else
        called, result, err = pcall(native_map.set_position,
          store_id, snapshot.x, snapshot.y, restored_z)
      end
      if not called then return nil, tostring(result) end
      if not result then return nil, tostring(err or "native map operation failed") end
      restore_room_edit(room, snapshot)
      room._store_z = positioned and restored_z or nil
      room._store_layer = snapshot.store_layer or snapshot.layer or "default"
      advance_store_version()
      local written, write_err = write_room_to_store(room, "room_move",
        { changed_fields = { layer = true } })
      if not written then
        return nil, tostring(write_err or "native map operation failed")
      end
    else
      restore_room_edit(room, snapshot)
      local ok, err = write_room_to_store(room, "room_edit",
        { changed_fields = changed_fields or {} })
      if not ok then return nil, tostring(err or "native map operation failed") end
    end
  end
  if not (native_map and position_only) then restore_room_edit(room, snapshot) end
  if not native_map then
    local ok, err = sync_legacy_room(room)
    if not ok then return nil, err end
  end
  schedule_autosave()
  return true
end

refresh_stored_room = function(ext_id, store_id)
  if not native_map then return end
  local ok, stored = pcall(native_map.get_room, store_id)
  if ok and stored then
    stored_room_by_ext[ext_id] = copy_table(stored)
    store_id_by_ext[ext_id] = store_id
    store_ext_by_id[store_id] = ext_id
    store_flags_by_ext[ext_id] = stored.flags or 0
  else
    stored_room_by_ext[ext_id] = nil
  end
end

local function collision_in_memory(room, x, y, z)
  local winner
  for id, candidate in pairs(map.rooms) do
    local candidate_z = candidate._store_z
    if candidate_z == nil then candidate_z = z_for_layer(candidate.area, candidate.layer) end
    if id ~= room.id and candidate.area == room.area and candidate.x == x
        and candidate.y == y and candidate_z == z
        and (winner == nil or id < winner.id) then winner = candidate end
  end
  return winner
end

local function fallback_position(room, store_id, x, y, z, opts)
  local collided = collision_in_memory(room, x, y, z)
  local px, py = x, y
  if collided and not opts.force and not opts.spiral then
    return nil, "position occupied",
      { collided_with = collided.id, x = x, y = y, z = z }
  end
  if collided and opts.spiral then
    local found = false
    local radius = opts.max_radius or 64
    for distance = 1, radius do
      for sx = -distance, distance do
        local ay = distance - math.abs(sx)
        local first_y, last_y = -ay, ay
        for sy = first_y, last_y, math.max(1, last_y - first_y) do
          if not collision_in_memory(room, x + sx, y + sy, z) then
            px, py, found = x + sx, y + sy, true
            break
          end
        end
        if found then break end
      end
      if found then break end
    end
    if not found then return nil, "no free position in radius" end
  end
  if native_map then
    local ok, result, err = pcall(native_map.set_position, store_id, px, py, z)
    if not ok then return nil, tostring(result) end
    if not result then return nil, tostring(err or "native map operation failed") end
  end
  return true, { x = px, y = py, z = z, shifted = px ~= x or py ~= y,
    collided_with = (px ~= x or py ~= y) and collided and collided.id or nil }
end

local function place_room(room, x, y, z, opts)
  local store_id
  if native_map then
    local resolve_err
    store_id, resolve_err = room_store_id(room.id)
    if not store_id then return nil, resolve_err end
  end
  if native_map and type(native_map.place) == "function" then
    local place_opts = {}
    if opts.force then place_opts.force = true end
    if opts.spiral then place_opts.resolve = "spiral" end
    if opts.max_radius then place_opts.max_radius = opts.max_radius end
    local called, placed, info_or_err, collision = pcall(
      native_map.place, store_id, x, y, z, place_opts)
    if not called then return nil, tostring(placed) end
    if not placed then return nil, tostring(info_or_err or "native map operation failed"), collision end
    return true, info_or_err, store_id
  end
  local ok, info, collision = fallback_position(room, store_id, x, y, z, opts)
  if not ok then return nil, info, collision end
  return true, info, store_id
end

local function move_room_impl(room_id, target, opts)
  ensure_character_context()
  maybe_activate_native_map()
  local room, room_err = edit_room(room_id)
  if not room then return nil, room_err end
  opts = opts or {}
  if type(opts) ~= "table" then return nil, "options must be a table" end
  opts = copy_table(opts)
  if opts.resolve ~= nil then
    if opts.resolve ~= "spiral" then return nil, "resolve must be 'spiral'" end
    opts.spiral = true
  end
  if opts.force and opts.spiral then return nil, "force and spiral are mutually exclusive" end

  local current_z = room._store_z
  if current_z == nil then current_z = z_for_layer(room.area, room.layer) end
  local x, y, z
  if type(target) == "string" then
    local dir = normalize_dir(target:lower())
    local offset = position_offsets[dir]
    if not offset then return nil, "unknown movement direction '" .. target .. "'" end
    if room.x == nil or room.y == nil then return nil, "room is unplaced" end
    x, y, z = room.x + offset[1], room.y + offset[2], current_z + offset[3]
  elseif type(target) == "table" then
    if target.dir then
      return move_room_impl(room.id, target.dir, target)
    end
    x, y = tonumber(target.x), tonumber(target.y)
    z = target.z == nil and current_z or tonumber(target.z)
    if target.force ~= nil then opts.force = target.force end
    if target.spiral ~= nil then opts.spiral = target.spiral end
    if target.resolve ~= nil then
      if target.resolve ~= "spiral" then return nil, "resolve must be 'spiral'" end
      opts.spiral = true
    end
    if target.max_radius ~= nil then opts.max_radius = target.max_radius end
    if opts.force and opts.spiral then return nil, "force and spiral are mutually exclusive" end
  end
  if not x or not y or not z or x ~= math.floor(x) or y ~= math.floor(y)
      or z ~= math.floor(z) then
    return nil, "x, y, and z must be integers"
  end
  if opts.force ~= nil and type(opts.force) ~= "boolean" then
    return nil, "force must be a boolean"
  end
  if opts.spiral ~= nil and type(opts.spiral) ~= "boolean" then
    return nil, "spiral must be a boolean"
  end
  if opts.max_radius ~= nil and (type(opts.max_radius) ~= "number"
      or opts.max_radius < 1 or opts.max_radius > 4096
      or opts.max_radius ~= math.floor(opts.max_radius)) then
    return nil, "max_radius must be a positive integer at most 4096"
  end

  local before = room_edit_snapshot(room)
  local placed, info, store_id, collision = place_room(room, x, y, z, opts)
  if not placed then return nil, info, store_id or collision end
  room.x, room.y = info.x, info.y
  room._store_z = info.z
  room.layer = layer_for_z(room.area, info.z)
  room._store_layer = room.layer
  if room.id == map.current_room_id then map.current_layer = room.layer end
  if native_map then
    local written, write_err = write_room_to_store(room, "room_move",
      { changed_fields = { layer = true } })
    if not written then return nil, tostring(write_err) end
    advance_store_version()
  else
    legacy_all_rooms[room.id] = room_for_legacy_store(room, legacy_all_rooms[room.id])
  end
  local after = room_edit_snapshot(room)
  schedule_autosave()
  push_undo("move room " .. room.id,
    function() return apply_room_snapshot(room, before, true) end,
    function() return apply_room_snapshot(room, after, true) end)
  return true, copy_table(info)
end

-- Supported forms:
--   move_room({room_id=, x=, y=, z=, force=, spiral=})
--   move_room(room_id, {x=, y=, z=}, opts)
--   move_room(room_id, "n", opts)
--   move_room(nil, x, y, [z], opts)          -- current room
--   move_room(room_id, x, y, z, opts)        -- specified room
function M.move_room(...)
  local argc = select("#", ...)
  local a, b, c, d, e = ...
  if type(a) == "table" then
    return move_room_impl(a.room_id or a.id, a, a)
  end
  if a == nil then
    if type(b) == "table" or type(b) == "string" then
      return move_room_impl(nil, b, c)
    end
    local z, opts = type(d) == "number" and d or nil,
      type(d) == "table" and d or e
    return move_room_impl(nil, { x = b, y = c, z = z }, opts)
  end
  if type(a) == "string" then
    if valid_room_id(a) and (type(b) == "table" or type(b) == "string") then
      return move_room_impl(a, b, c)
    end
    return move_room_impl(nil, a, b)
  end
  if type(b) == "table" or type(b) == "string" then
    return move_room_impl(a, b, c)
  end
  if type(d) == "number" then
    return move_room_impl(a, { x = b, y = c, z = d }, e)
  end
  if argc >= 3 then
    return move_room_impl(a, { x = b, y = c }, d)
  end
  return nil, "explicit room movement requires a room id and coordinates"
end

local function add_exit_name(room, dir)
  for _, value in ipairs(room.exits or {}) do if value == dir then return end end
  room.exits[#room.exits + 1] = dir
  table.sort(room.exits, dir_before)
end

local function remove_exit_name(room, dir)
  for i = #(room.exits or {}), 1, -1 do
    if room.exits[i] == dir then table.remove(room.exits, i) end
  end
end

local function apply_memory_exit(room, dir, to_id, fields)
  add_exit_name(room, dir)
  room.connections[dir] = to_id
  room.suppressed_connections[dir] = nil
  room.exit_details = room.exit_details or {}
  room.exit_details[dir] = copy_table(fields or {})
end

local function sync_memory_exit_from_stored(room, dir, stored)
  local exit = stored and stored.exits and stored.exits[dir]
  if not exit then
    remove_exit_name(room, dir)
    room.connections[dir] = nil
    room.suppressed_connections[dir] = nil
    if room.exit_details then room.exit_details[dir] = nil end
    return
  end
  local target_ext = exit.to_ext_id
  if not target_ext and exit.to then target_ext = store_ext_by_id[exit.to] end
  local target = numeric_ext_id(target_ext)
  add_exit_name(room, dir)
  room.connections[dir] = target ~= room.id and target or nil
  room.suppressed_connections[dir] = nil
  room.exit_details = room.exit_details or {}
  room.exit_details[dir] = exit_detail_from_store(exit)
end

local function remove_memory_exit(room, dir)
  remove_exit_name(room, dir)
  room.connections[dir] = nil
  room.suppressed_connections[dir] = nil
  if room.exit_details then room.exit_details[dir] = nil end
end

local function native_exit_snapshot(store_id, dir)
  local stored, err = native_map.get_room(store_id)
  if not stored then return nil, err end
  return copy_table(stored.exits and stored.exits[dir] or nil)
end

local function exit_write_fields(snapshot)
  if not snapshot then return nil end
  local fields = {}
  if snapshot.to ~= nil then fields.to = snapshot.to
  elseif snapshot.to_ext_id ~= nil then fields.to_ext = snapshot.to_ext_id
  else fields.to = native_map.NULL end
  for _, key in ipairs({"command", "weight", "locked", "door", "user_data"}) do
    if snapshot[key] ~= nil then fields[key] = copy_table(snapshot[key]) end
  end
  return fields
end

local function restore_native_exits(changes, state_key)
  state_key = state_key or "before"
  local function restore_all()
    for _, change in ipairs(changes) do
      store_must(native_map.remove_exit(change.store_id, change.dir))
      local snapshot = change[state_key]
      if snapshot then
        store_must(native_map.add_exit(change.store_id, change.dir,
          exit_write_fields(snapshot)))
      end
    end
    return true
  end
  local called, result, err
  if type(native_map.batch) == "function" then
    called, result, err = pcall(native_map.batch, restore_all)
  else
    called, result = pcall(restore_all)
  end
  if not called then return nil, tostring(result) end
  if not result then return nil, tostring(err or "native map operation failed") end
  return true
end

local function apply_exit_edit(changes, state_key, rooms)
  if native_map then
    local restored, restore_err = restore_native_exits(changes, state_key)
    if not restored then return nil, restore_err end
    local refreshed = {}
    for _, change in ipairs(changes) do
      if not refreshed[change.store_id] then
        local ext_id = store_ext_by_id[change.store_id]
        if ext_id then refresh_stored_room(ext_id, change.store_id) end
        refreshed[change.store_id] = true
      end
    end
    advance_store_version()
  end
  for _, item in ipairs(rooms) do
    restore_room_edit(item.room, item[state_key])
    if not native_map then
      legacy_all_rooms[item.room.id] = room_for_legacy_store(item.room,
        legacy_all_rooms[item.room.id])
    end
  end
  schedule_autosave()
  return true
end

local function edit_bidirectional(opts)
  if opts.bidirectional ~= nil then return opts.bidirectional end
  return not opts.oneway
end

function M.link_rooms(from_id, dir, to_id, opts)
  ensure_character_context()
  maybe_activate_native_map()
  local from, from_err = edit_room(from_id)
  if not from then return nil, from_err end
  local destination, to_err = edit_room(to_id)
  if not destination then return nil, to_err end
  if type(dir) ~= "string" or dir == "" then
    return nil, "direction or command must be non-empty"
  end
  opts = opts or {}
  if type(opts) ~= "table" then return nil, "options must be a table" end
  if opts.oneway ~= nil and type(opts.oneway) ~= "boolean" then
    return nil, "oneway must be a boolean"
  end
  dir = normalize_dir(dir)
  local bidirectional = edit_bidirectional(opts)
  if type(bidirectional) ~= "boolean" then return nil, "oneway must be a boolean" end
  local reverse = opts.reverse_dir or opts.reverse
  if reverse and (type(reverse) ~= "string" or reverse == "") then
    return nil, "reverse_dir must be a non-empty string"
  end
  if reverse then reverse = normalize_dir(reverse) end
  if bidirectional and not reverse then reverse = edit_reverse_dirs[dir] end
  if bidirectional and not reverse then
    return nil, "custom bidirectional exit requires reverse_dir"
  end
  local fields = {
    command = opts.command, weight = opts.weight, locked = opts.locked,
    door = opts.door, user_data = manual_exit_user_data(opts.user_data),
  }
  local reverse_fields = {
    command = opts.reverse_command, weight = opts.weight, locked = opts.locked,
    door = opts.door, user_data = manual_exit_user_data(opts.user_data),
  }
  local from_before = room_edit_snapshot(from)
  local to_before = room_edit_snapshot(destination)
  local native_changes = {}
  local from_store, to_store
  if native_map then
    local resolve_err
    from_store, resolve_err = room_store_id(from.id)
    if not from_store then return nil, resolve_err end
    to_store, resolve_err = room_store_id(destination.id)
    if not to_store then return nil, resolve_err end
    local snapshot, snapshot_err = native_exit_snapshot(from_store, dir)
    if snapshot_err then return nil, snapshot_err end
    if opts.user_data == nil and snapshot and snapshot.user_data ~= nil then
      fields.user_data = manual_exit_user_data(snapshot.user_data)
    end
    native_changes[#native_changes + 1] = { store_id = from_store, dir = dir, before = snapshot }
    if bidirectional then
      snapshot, snapshot_err = native_exit_snapshot(to_store, reverse)
      if snapshot_err then return nil, snapshot_err end
      if opts.user_data == nil and snapshot and snapshot.user_data ~= nil then
        reverse_fields.user_data = manual_exit_user_data(snapshot.user_data)
      end
      native_changes[#native_changes + 1] = {
        store_id = to_store, dir = reverse, before = snapshot,
      }
    end
    local native_opts = copy_table(fields)
    native_opts.bidirectional = bidirectional
    if reverse then native_opts.reverse_dir = reverse end
    if opts.reverse_command ~= nil then native_opts.reverse_command = opts.reverse_command end
    local called, result, second_or_err
    if type(native_map.link) == "function" then
      called, result, second_or_err = pcall(native_map.link,
        from_store, dir, to_store, native_opts)
    else
      local function fallback_link()
        store_must(native_map.add_exit(from_store, dir, {
          to = to_store, command = fields.command, weight = fields.weight,
          locked = fields.locked, door = fields.door, user_data = fields.user_data,
        }))
        if bidirectional then
          store_must(native_map.add_exit(to_store, reverse, {
            to = from_store, command = reverse_fields.command,
            weight = reverse_fields.weight, locked = reverse_fields.locked,
            door = reverse_fields.door, user_data = reverse_fields.user_data,
          }))
        end
        return true
      end
      if type(native_map.batch) == "function" then
        called, result, second_or_err = pcall(native_map.batch, fallback_link)
      else
        called, result = pcall(fallback_link)
      end
    end
    if not called then return nil, tostring(result) end
    if not result then return nil, tostring(second_or_err or "native map operation failed") end
  end

  apply_memory_exit(from, dir, destination.id, fields)
  if bidirectional then apply_memory_exit(destination, reverse, from.id, reverse_fields) end
  if native_map then
    refresh_stored_room(tostring(from.id), from_store)
    refresh_stored_room(tostring(destination.id), to_store)
    sync_memory_exit_from_stored(from, dir, stored_room_by_ext[tostring(from.id)])
    if bidirectional then
      sync_memory_exit_from_stored(destination, reverse,
        stored_room_by_ext[tostring(destination.id)])
    end
    for _, change in ipairs(native_changes) do
      change.after = native_exit_snapshot(change.store_id, change.dir)
    end
    advance_store_version()
  else
    legacy_all_rooms[from.id] = room_for_legacy_store(from, legacy_all_rooms[from.id])
    legacy_all_rooms[destination.id] = room_for_legacy_store(destination,
      legacy_all_rooms[destination.id])
  end
  local rooms = {
    { room = from, before = from_before, after = room_edit_snapshot(from) },
    { room = destination, before = to_before, after = room_edit_snapshot(destination) },
  }
  schedule_autosave()
  push_undo("link " .. from.id .. " " .. dir,
    function() return apply_exit_edit(native_changes, "before", rooms) end,
    function() return apply_exit_edit(native_changes, "after", rooms) end)
  return true
end

function M.unlink_rooms(from_id, dir, opts)
  ensure_character_context()
  maybe_activate_native_map()
  local from, from_err = edit_room(from_id)
  if not from then return nil, from_err end
  if type(dir) ~= "string" or dir == "" then
    return nil, "direction or command must be non-empty"
  end
  opts = opts or {}
  if type(opts) ~= "table" then return nil, "options must be a table" end
  if opts.oneway ~= nil and type(opts.oneway) ~= "boolean" then
    return nil, "oneway must be a boolean"
  end
  dir = normalize_dir(dir)
  local bidirectional = edit_bidirectional(opts)
  if type(bidirectional) ~= "boolean" then return nil, "oneway must be a boolean" end
  local reverse = opts.reverse_dir or opts.reverse
  if reverse and (type(reverse) ~= "string" or reverse == "") then
    return nil, "reverse_dir must be a non-empty string"
  end
  if reverse then reverse = normalize_dir(reverse) end
  if bidirectional and not reverse then reverse = edit_reverse_dirs[dir] end
  if bidirectional and not reverse then
    return nil, "custom bidirectional exit requires reverse_dir"
  end
  local destination_id = from.connections[dir]
  local destination = destination_id and map.rooms[destination_id] or nil
  local from_before = room_edit_snapshot(from)
  local to_before = destination and room_edit_snapshot(destination) or nil
  local native_changes = {}
  local from_store, to_store
  if native_map then
    local resolve_err
    from_store, resolve_err = room_store_id(from.id)
    if not from_store then return nil, resolve_err end
    local forward, snapshot_err = native_exit_snapshot(from_store, dir)
    if snapshot_err then return nil, snapshot_err end
    native_changes[#native_changes + 1] = { store_id = from_store, dir = dir, before = forward }
    if forward and forward.to then
      to_store = forward.to
      local reverse_before
      if bidirectional then
        reverse_before, snapshot_err = native_exit_snapshot(to_store, reverse)
        if snapshot_err then return nil, snapshot_err end
        native_changes[#native_changes + 1] = {
          store_id = to_store, dir = reverse, before = reverse_before,
        }
      end
    end
    local called, removed, reverse_or_err
    if type(native_map.unlink) == "function" then
      called, removed, reverse_or_err = pcall(native_map.unlink, from_store, dir, {
        bidirectional = bidirectional, reverse_dir = reverse,
      })
    else
      local function fallback_unlink()
        local forward_removed = store_must(native_map.remove_exit(from_store, dir))
        local reverse_removed = false
        if bidirectional and to_store then
          local reverse_exit = native_exit_snapshot(to_store, reverse)
          if reverse_exit and reverse_exit.to == from_store then
            reverse_removed = store_must(native_map.remove_exit(to_store, reverse))
          end
        end
        return forward_removed, reverse_removed
      end
      if type(native_map.batch) == "function" then
        called, removed, reverse_or_err = pcall(native_map.batch, fallback_unlink)
      else
        called, removed, reverse_or_err = pcall(fallback_unlink)
      end
    end
    if not called then return nil, tostring(removed) end
    if removed == nil then return nil, tostring(reverse_or_err or "native map operation failed") end
  end

  remove_memory_exit(from, dir)
  if bidirectional and destination and destination.connections[reverse] == from.id then
    remove_memory_exit(destination, reverse)
  end
  if native_map then
    refresh_stored_room(tostring(from.id), from_store)
    if destination and to_store then refresh_stored_room(tostring(destination.id), to_store) end
    for _, change in ipairs(native_changes) do
      change.after = native_exit_snapshot(change.store_id, change.dir)
    end
    advance_store_version()
  else
    legacy_all_rooms[from.id] = room_for_legacy_store(from, legacy_all_rooms[from.id])
    if destination then
      legacy_all_rooms[destination.id] = room_for_legacy_store(destination,
        legacy_all_rooms[destination.id])
    end
  end
  local rooms = {
    { room = from, before = from_before, after = room_edit_snapshot(from) },
  }
  if destination and to_before then
    rooms[#rooms + 1] = {
      room = destination, before = to_before, after = room_edit_snapshot(destination),
    }
  end
  schedule_autosave()
  push_undo("unlink " .. from.id .. " " .. dir,
    function() return apply_exit_edit(native_changes, "before", rooms) end,
    function() return apply_exit_edit(native_changes, "after", rooms) end)
  return true
end

function M.undo()
  local entry = table.remove(undo_stack)
  if not entry then return nil, "nothing to undo" end
  local ok, result, err = pcall(entry.revert)
  if not ok or not result then
    undo_stack[#undo_stack + 1] = entry
    return nil, tostring(ok and err or result)
  end
  redo_stack[#redo_stack + 1] = entry
  return true, entry.label
end

function M.redo()
  local entry = table.remove(redo_stack)
  if not entry then return nil, "nothing to redo" end
  if type(entry.apply) ~= "function" then
    redo_stack[#redo_stack + 1] = entry
    return nil, "operation cannot be redone"
  end
  local ok, result, err = pcall(entry.apply)
  if not ok or not result then
    redo_stack[#redo_stack + 1] = entry
    return nil, tostring(ok and err or result)
  end
  undo_stack[#undo_stack + 1] = entry
  if #undo_stack > UNDO_LIMIT then table.remove(undo_stack, 1) end
  return true, entry.label
end

local function edit_room_field(room_id, label, changed_fields, mutate)
  ensure_character_context()
  maybe_activate_native_map()
  local room, room_err = edit_room(room_id)
  if not room then return nil, room_err end
  local before = room_edit_snapshot(room)
  mutate(room)
  local after = room_edit_snapshot(room)
  local ok, err = apply_room_snapshot(room, after, false, changed_fields)
  if not ok then restore_room_edit(room, before); return nil, err end
  push_undo(label .. " " .. room.id,
    function() return apply_room_snapshot(room, before, false, changed_fields) end,
    function() return apply_room_snapshot(room, after, false, changed_fields) end)
  return true, room
end

function M.rename_room(room_id, name)
  if type(name) ~= "string" or name:match("^%s*$") then
    return nil, "room name must be non-empty"
  end
  name = name:match("^%s*(.-)%s*$")
  return edit_room_field(room_id, "rename room",
    { mapper = { name_override = true } }, function(room)
      room.name = name
      local data = type(room.user_data) == "table" and copy_table(room.user_data) or {}
      if type(data.mapper) ~= "table" then data.mapper = {} end
      data.mapper.name_override = name
      room.user_data = data
    end)
end

function M.set_room_area(area, room_id)
  if type(area) ~= "string" or area:match("^%s*$") then
    return nil, "area name must be non-empty"
  end
  area = area:match("^%s*(.-)%s*$")
  return edit_room_field(room_id, "set room area",
    { mapper = { area_override = true } }, function(room)
      room.area = area
      local data = type(room.user_data) == "table" and copy_table(room.user_data) or {}
      if type(data.mapper) ~= "table" then data.mapper = {} end
      data.mapper.area_override = area
      room.user_data = data
    end)
end

function M.set_room_note(note, room_id)
  if note ~= nil and type(note) ~= "string" then return nil, "note must be a string" end
  return edit_room_field(room_id, note == nil and "clear room note" or "set room note",
    { user_data = { note = true } },
    function(room)
      local data = type(room.user_data) == "table" and copy_table(room.user_data) or {}
      if note == nil or note == "" then data.note = nil else data.note = note end
      room.user_data = next(data) and data or {}
    end)
end

function M.set_room_terrain(terrain, room_id)
  if terrain ~= nil and (type(terrain) ~= "string" or terrain:match("^%s*$")) then
    return nil, "terrain must be a non-empty string"
  end
  return edit_room_field(room_id,
    terrain == nil and "clear room terrain" or "set room terrain",
    { terrain = true },
    function(room) room.terrain = terrain end)
end

function M.unplace_room(room_id)
  ensure_character_context()
  maybe_activate_native_map()
  local room, room_err = edit_room(room_id)
  if not room then return nil, room_err end
  local before = room_edit_snapshot(room)
  local after = room_edit_snapshot(room)
  after.x, after.y, after.store_z = nil, nil, nil
  local ok, err = apply_room_snapshot(room, after, true)
  if not ok then return nil, err end
  push_undo("unplace room " .. room.id,
    function() return apply_room_snapshot(room, before, true) end,
    function() return apply_room_snapshot(room, after, true) end)
  return true, room
end

local function snapshot_deleted_room(room)
  local state = {
    room = room, snapshot = room_edit_snapshot(room), incoming = {},
    native_incoming = {}, was_current = map.current_room_id == room.id, waypoints = {},
  }
  for name, id in pairs(map.waypoints) do
    if id == room.id then state.waypoints[name] = true end
  end
  for _, source in pairs(map.rooms) do
    if source.id ~= room.id then
      for dir, destination in pairs(source.connections or {}) do
        if destination == room.id then
          state.incoming[#state.incoming + 1] = {
            room = source, dir = dir, snapshot = room_edit_snapshot(source),
          }
        end
      end
    end
  end
  if native_map and type(native_map.incoming) == "function" then
    local store_id = room_store_id(room.id)
    local incoming = {}
    if store_id then
      local called, result, err = pcall(native_map.incoming, store_id)
      if called and result then incoming = result
      elseif not called or err ~= nil then
        store_write_result("room_delete", false, called and err or result)
      end
    end
    for _, item in ipairs(incoming or {}) do
      state.native_incoming[#state.native_incoming + 1] = {
        from = item.from, from_ext = store_ext_by_id[item.from], dir = item.dir,
        exit = native_exit_snapshot(item.from, item.dir),
      }
    end
  end
  return state
end

local function delete_room_state(state)
  local room = state.room
  if native_map then
    local store_id, _, resolve_err = resolve_live_store_room(tostring(room.id))
    if resolve_err then return nil, tostring(resolve_err) end
    if not store_id then return nil, "room is not in the native map" end
    local native_incoming = {}
    if type(native_map.incoming) == "function" then
      local called, result, err = pcall(native_map.incoming, store_id)
      if not called or result == nil then
        return nil, tostring(called and err or result or "native map operation failed")
      end
      native_incoming = result
    end
    local function remove_native()
      for _, incoming in ipairs(native_incoming or {}) do
        store_must(native_map.remove_exit(incoming.from, incoming.dir))
      end
      return store_must(native_map.delete_room(store_id))
    end
    local ok, result = pcall(function()
      if type(native_map.batch) == "function" then return native_map.batch(remove_native) end
      return remove_native()
    end)
    if not ok or not result then return nil, tostring(result or "native map operation failed") end
    invalidate_cached_store_row(tostring(room.id), store_id)
    owned_store_ids[store_id], owned_store_exts[tostring(room.id)] = nil, nil
    advance_store_version()
  end
  for _, incoming in ipairs(state.incoming) do remove_memory_exit(incoming.room, incoming.dir) end
  map.rooms[room.id], legacy_all_rooms[room.id] = nil, nil
  for name in pairs(state.waypoints) do map.waypoints[name] = nil end
  if map.current_room_id == room.id then map.current_room_id = nil end
  schedule_autosave()
  return true
end

local function restore_deleted_room(state)
  local room = state.room
  restore_room_edit(room, state.snapshot)
  map.rooms[room.id] = room
  if native_map then
    local ok, err = write_room_to_store(room, "room_restore")
    if not ok then map.rooms[room.id] = nil; return nil, tostring(err) end
  else
    legacy_all_rooms[room.id] = room_for_legacy_store(room)
  end
  if native_map then
    local to_store = room_store_id(room.id)
    for _, incoming in ipairs(state.native_incoming or {}) do
      local from_store = incoming.from_ext and native_map.room_by_ext(incoming.from_ext)
        or incoming.from
      if from_store and incoming.exit then
        local fields = exit_write_fields(incoming.exit)
        fields.to, fields.to_ext = to_store, nil
        local ok, result, err = pcall(native_map.add_exit, from_store, incoming.dir, fields)
        if not ok or not result then return nil, tostring(ok and err or result) end
      end
    end
  end
  for _, incoming in ipairs(state.incoming) do
    restore_room_edit(incoming.room, incoming.snapshot)
    if native_map then
      local from_store = room_store_id(incoming.room.id)
      refresh_stored_room(tostring(incoming.room.id), from_store)
    else
      legacy_all_rooms[incoming.room.id] = room_for_legacy_store(incoming.room)
    end
  end
  for name in pairs(state.waypoints) do map.waypoints[name] = room.id end
  if native_map and type(native_map.set_waypoint) == "function" then
    local store_id = room_store_id(room.id)
    for name in pairs(state.waypoints) do
      local ok, result, err = pcall(native_map.set_waypoint, name, store_id)
      if not ok or not result then return nil, tostring(ok and err or result) end
    end
  end
  if state.was_current then map.current_room_id = room.id end
  if native_map then
    advance_store_version()
  end
  schedule_autosave()
  return true
end

function M.delete_room(room_id)
  ensure_character_context()
  maybe_activate_native_map()
  local room, room_err = edit_room(room_id)
  if not room then return nil, room_err end
  local state = snapshot_deleted_room(room)
  local ok, err = delete_room_state(state)
  if not ok then return nil, err end
  push_undo("delete room " .. room.id,
    function() return restore_deleted_room(state) end,
    function() return delete_room_state(state) end)
  return true, room.id
end

local function next_edit_room_id()
  local id = 1
  for existing in pairs(map.rooms) do if existing >= id then id = existing + 1 end end
  if native_map and type(native_map.room_by_ext) == "function" then
    while native_map.room_by_ext(tostring(id)) do id = id + 1 end
  end
  return id
end

function M.dig_room(dir, name, opts)
  ensure_character_context()
  maybe_activate_native_map()
  opts = opts or {}
  local current, current_err = edit_room(nil)
  if not current then return nil, current_err end
  dir = type(dir) == "string" and normalize_dir(dir) or nil
  local offset = dir and position_offsets[dir] or nil
  if not offset then return nil, "dig direction must be a map direction" end
  if opts.force and opts.spiral then return nil, "force and spiral are mutually exclusive" end
  local z = current._store_z
  if z == nil then z = z_for_layer(current.area, current.layer) end
  if current.x == nil or current.y == nil then return nil, "current room is unplaced" end
  local id = next_edit_room_id()
  local room = {
    id = id, name = name and name ~= "" and name or "New room", area = current.area,
    exits = {}, connections = {}, exit_details = {}, suppressed_connections = {},
    x = current.x + offset[1], y = current.y + offset[2],
    layer = layer_for_z(current.area, z + offset[3]), _store_z = z + offset[3],
    virtual = false, last_seen = lera.time(), user_data = {},
  }
  map.rooms[id] = room
  if native_map then
    local written, write_err = write_room_to_store(room, "dig")
    if not written then map.rooms[id] = nil; return nil, write_err end
  end
  local placed, info, store_id = place_room(room, room.x, room.y, room._store_z, opts)
  if not placed then
    if native_map then
      local doomed = snapshot_deleted_room(room)
      delete_room_state(doomed)
    else
      map.rooms[id] = nil
    end
    return nil, info, store_id
  end
  room.x, room.y, room._store_z = info.x, info.y, info.z
  room.layer = layer_for_z(room.area, info.z)
  local written, write_err = write_room_to_store(room, "dig")
  if not written then map.rooms[id] = nil; return nil, write_err end
  local previous_suppress_undo = suppress_undo
  suppress_undo = true
  local called, linked, link_err = pcall(M.link_rooms, current.id, dir, id, opts)
  suppress_undo = previous_suppress_undo
  if not called or not linked then
    local cleanup = snapshot_deleted_room(room)
    delete_room_state(cleanup)
    return nil, called and link_err or tostring(linked)
  end
  local state = snapshot_deleted_room(room)
  push_undo("dig room " .. id,
    function() return delete_room_state(state) end,
    function() return restore_deleted_room(state) end)
  return true, room
end

-- Concise aliases for callers that mirror the /map editor verbs.
M.dig = M.dig_room
M.delete = M.delete_room
M.rename = M.rename_room
M.set_area = M.set_room_area
M.set_note = M.set_room_note
M.set_terrain = M.set_room_terrain
M.unplace = M.unplace_room

local function parse_command_line(text)
  local words = {}
  local current = {}
  local quote
  local escaped = false
  local function finish()
    if #current > 0 then
      words[#words + 1] = table.concat(current)
      current = {}
    end
  end
  text = tostring(text or "")
  for i = 1, #text do
    local char = text:sub(i, i)
    if escaped then
      current[#current + 1] = char
      escaped = false
    elseif char == "\\" and quote then
      escaped = true
    elseif quote then
      if char == quote then quote = nil
      else current[#current + 1] = char end
    elseif (char == "\"" or char == "'") and #current == 0 then
      quote = char
    elseif char:match("%s") then
      finish()
    else
      current[#current + 1] = char
    end
  end
  if escaped then current[#current + 1] = "\\" end
  finish()
  return words, quote and "unterminated quote" or nil
end

local function room_exit_labels(room)
  local labels = {}
  for _, dir in ipairs(room.exits or {}) do
    local detail = room.exit_details and room.exit_details[dir]
    if detail and type(detail.command) == "string" and detail.command ~= ""
        and detail.command ~= dir then
      labels[#labels + 1] = dir .. " (" .. detail.command .. ")"
    else
      labels[#labels + 1] = dir
    end
  end
  return labels
end

local function print_move_error(err, collision)
  if err == "position occupied" and collision and collision.collided_with then
    local other = map.rooms[numeric_ext_id(store_ext_by_id[collision.collided_with] or "")]
      or map.rooms[collision.collided_with]
    local label = other and ("'" .. other.name .. "' (id=" .. other.id .. ")")
      or ("room " .. tostring(collision.collided_with))
    print("[mapper] Move blocked by " .. label
      .. "; use --force to stack or --spiral to find a free cell")
  else
    print("[mapper] Could not move room: " .. tostring(err))
  end
end

local function handle_move_command(args)
  local values, opts = {}, {}
  for i = 2, #args do
    local value = args[i]
    if value == "--force" then opts.force = true
    elseif value == "--spiral" then opts.spiral = true
    elseif value:sub(1, 2) == "--" then
      print("[mapper] Unknown move option: " .. value)
      return
    else values[#values + 1] = value end
  end
  if opts.force and opts.spiral then
    print("[mapper] --force and --spiral cannot be used together")
    return
  end
  local target
  if #values == 1 then
    target = values[1]
  elseif #values == 2 or #values == 3 then
    target = { x = tonumber(values[1]), y = tonumber(values[2]),
      z = values[3] and tonumber(values[3]) or nil }
  else
    print("[mapper] Usage: /map move <x> <y> [z] [--force|--spiral]"
      .. " or /map move <dir> [--force|--spiral]")
    return
  end
  local ok, info_or_err, collision = move_room_impl(nil, target, opts)
  if not ok then print_move_error(info_or_err, collision); return end
  print(string.format("[mapper] Moved room to %d,%d,%d%s", info_or_err.x,
    info_or_err.y, info_or_err.z, info_or_err.shifted and " (spiral)" or ""))
end

local function handle_link_command(args)
  if not args[2] or not args[3] then
    print("[mapper] Usage: /map link <dir_or_quoted_cmd> <to_id> [--oneway]"
      .. " [--reverse <rev_dir>] [--command <cmd>]")
    return
  end
  local opts = {}
  local i = 4
  while i <= #args do
    local value = args[i]
    if value == "--oneway" then opts.oneway = true
    elseif value == "--reverse" or value == "--command" then
      if not args[i + 1] then
        print("[mapper] Missing value for " .. value)
        return
      end
      if value == "--reverse" then opts.reverse_dir = args[i + 1]
      else opts.command = args[i + 1] end
      i = i + 1
    else
      print("[mapper] Unknown link option: " .. value)
      return
    end
    i = i + 1
  end
  local current = map.current_room_id
  if not current then print("[mapper] Could not link rooms: no current room"); return end
  local ok, err = M.link_rooms(current, args[2], args[3], opts)
  if not ok then print("[mapper] Could not link rooms: " .. tostring(err)); return end
  print("[mapper] Linked " .. args[2] .. " to room " .. tostring(args[3])
    .. (opts.oneway and " (one-way)" or ""))
end

local function handle_unlink_command(args)
  if not args[2] then
    print("[mapper] Usage: /map unlink <dir_or_quoted_cmd> [--oneway]"
      .. " [--reverse <rev_dir>]")
    return
  end
  local opts = {}
  local i = 3
  while i <= #args do
    local value = args[i]
    if value == "--oneway" then opts.oneway = true
    elseif value == "--reverse" then
      if not args[i + 1] then print("[mapper] Missing value for --reverse"); return end
      opts.reverse_dir = args[i + 1]
      i = i + 1
    else
      print("[mapper] Unknown unlink option: " .. value)
      return
    end
    i = i + 1
  end
  local current = map.current_room_id
  if not current then print("[mapper] Could not unlink rooms: no current room"); return end
  local ok, err = M.unlink_rooms(current, args[2], opts)
  if not ok then print("[mapper] Could not unlink rooms: " .. tostring(err)); return end
  print("[mapper] Unlinked " .. args[2]
    .. (opts.oneway and " (one-way)" or ""))
end

local function parse_go_args(args)
  local target_parts = {}
  local opts = { avoid_locked = true }
  local show = false
  for i = 2, #args do
    local value = args[i]
    if value == "--locked" then opts.avoid_locked = false
    elseif value == "--show" then show = true
    elseif value:sub(1, 2) == "--" then
      return nil, nil, "unknown option " .. value
    else target_parts[#target_parts + 1] = value end
  end
  if #target_parts == 0 then return nil, nil, "target is required" end
  return table.concat(target_parts, " "), opts, nil, show
end

local function handle_go_command(args)
  local target, opts, parse_err, show = parse_go_args(args)
  if not target then
    print("[mapper] Usage: /map go <target> [--locked] [--show]"
      .. (parse_err and " (" .. parse_err .. ")" or ""))
    return
  end
  local route, destination, matches = M.find_path(target, opts)
  if not route then
    if matches then print_room_matches(matches)
    else print("[mapper] Cannot route to '" .. target .. "': " .. tostring(destination)) end
    return
  end
  local count = #(route.steps or {})
  if count == 0 then
    print("[mapper] Already at " .. destination.name .. " (id=" .. destination.id .. ")")
    return
  end
  print(string.format("[mapper] %s (id=%d): %d steps, cost %s",
    destination.name, destination.id, count, tostring(route.cost or "?")))
  if show then print_route(route); return end

  local speedwalk = plugin and plugin.get and plugin.get("speedwalk") or nil
  if not speedwalk or type(speedwalk.run_commands) ~= "function" then
    print_route(route)
    print("[mapper] Speedwalk is not loaded; route shown but no commands were sent")
    return
  end
  local commands, command_err = route_commands(route)
  if not commands then
    print("[mapper] Walk not started: " .. tostring(command_err))
    return
  end
  local ok, err = speedwalk.run_commands(commands, { source = "mapper" })
  if not ok then print("[mapper] Walk not started: " .. tostring(err)) end
end

local function current_store_id_for_edit()
  maybe_activate_native_map()
  if not native_map then return nil, MAP_EDIT_UNAVAILABLE end
  if not map.current_room_id or not map.rooms[map.current_room_id] then
    return nil, "no current room"
  end
  return room_store_id(map.current_room_id)
end

local function mutate_current(kind, value, dir)
  local store_id, resolve_err = current_store_id_for_edit()
  if not store_id then return nil, resolve_err end
  local setter
  if kind == "locked" then
    if dir then setter = native_map.set_exit_locked
    else setter = native_map.set_room_locked end
  else
    if dir then setter = native_map.set_exit_weight
    else setter = native_map.set_room_weight end
  end
  if type(setter) ~= "function" then return nil, MAP_EDIT_UNAVAILABLE end
  local ok, result, err
  if dir then ok, result, err = pcall(setter, store_id, normalize_dir(dir), value)
  else ok, result, err = pcall(setter, store_id, value) end
  if not ok then return nil, tostring(result) end
  if not result then return nil, tostring(err or "native map operation failed") end
  if kind == "weight" and not dir then
    map.rooms[map.current_room_id].weight = value
  end
  advance_store_version()
  return true
end

local function handle_lock_command(locked, dir)
  local ok, err = mutate_current("locked", locked, dir)
  if not ok then
    print("[mapper] Could not " .. (locked and "lock" or "unlock") .. ": " .. err)
    return
  end
  local subject = dir and ("exit " .. normalize_dir(dir)) or "current room"
  print("[mapper] " .. subject .. (locked and " locked" or " unlocked"))
end

local function handle_weight_command(value, dir)
  local weight = tonumber(value)
  if not weight or weight < 1 or weight ~= math.floor(weight) then
    print("[mapper] Usage: /map weight <positive integer> [dir]")
    return
  end
  local ok, err = mutate_current("weight", weight, dir)
  if not ok then print("[mapper] Could not set weight: " .. err); return end
  local subject = dir and ("exit " .. normalize_dir(dir)) or "current room"
  print("[mapper] " .. subject .. " weight set to " .. weight)
end

local function handle_dig_command(args)
  if not args[2] then
    print("[mapper] Usage: /map dig <dir> [name] [--oneway] [--reverse <dir>]"
      .. " [--command <cmd>] [--force|--spiral]")
    return
  end
  local opts, name_parts, i = {}, {}, 3
  while i <= #args do
    local value = args[i]
    if value == "--oneway" then opts.oneway = true
    elseif value == "--force" then opts.force = true
    elseif value == "--spiral" then opts.spiral = true
    elseif value == "--reverse" or value == "--command" then
      if not args[i + 1] then print("[mapper] Missing value for " .. value); return end
      if value == "--reverse" then opts.reverse_dir = args[i + 1]
      else opts.command = args[i + 1] end
      i = i + 1
    elseif value:sub(1, 2) == "--" then
      print("[mapper] Unknown dig option: " .. value); return
    else name_parts[#name_parts + 1] = value end
    i = i + 1
  end
  local ok, room_or_err, collision = M.dig_room(args[2], table.concat(name_parts, " "), opts)
  if not ok then print_move_error(room_or_err, collision); return end
  print("[mapper] Dug " .. args[2] .. " to " .. room_or_err.name
    .. " (id=" .. room_or_err.id .. ")")
end

local function parse_room_id_option(args, start_at)
  local parts, room_id, i = {}, nil, start_at
  while i <= #args do
    if args[i] == "--id" then
      if not args[i + 1] then return nil, nil, "missing value for --id" end
      room_id = valid_room_id(args[i + 1])
      if not room_id then return nil, nil, "invalid room id" end
      i = i + 1
    else parts[#parts + 1] = args[i] end
    i = i + 1
  end
  return parts, room_id
end

local function handle_rename_command(args)
  local parts, room_id, err = parse_room_id_option(args, 2)
  if err or not parts or #parts == 0 then
    print("[mapper] Usage: /map rename [--id <room_id>] <new name>")
    return
  end
  local ok, room_or_err = M.rename_room(room_id, table.concat(parts, " "))
  if not ok then print("[mapper] Could not rename room: " .. tostring(room_or_err)); return end
  print("[mapper] Renamed room " .. room_or_err.id .. " to " .. room_or_err.name)
end

local function handle_note_command(args)
  local room, err = edit_room(nil)
  if not room then print("[mapper] Could not read note: " .. err); return end
  if not args[2] then
    local note = type(room.user_data) == "table" and room.user_data.note or nil
    print("[mapper] Note: " .. (note and note ~= "" and note or "(none)"))
    return
  end
  local clear = args[2] == "--clear" and #args == 2
  if args[2]:sub(1, 2) == "--" and not clear then
    print("[mapper] Usage: /map note [text|--clear]"); return
  end
  local note = clear and nil or table.concat(args, " ", 2)
  if clear then note = nil end
  local ok, room_or_err = M.set_room_note(note)
  if not ok then print("[mapper] Could not update note: " .. tostring(room_or_err)); return end
  print(clear and "[mapper] Note cleared" or "[mapper] Note updated")
end

local function handle_map_command(args)
  local cmd = args[1] or "help"

  if cmd == "start" or cmd == "on" then
    M.start_mapping()

  elseif cmd == "stop" or cmd == "off" then
    M.stop_mapping()

  elseif cmd == "toggle" then
    M.toggle_mapping()

  elseif cmd == "status" or cmd == "info" then
    print("[mapper] Mapping: always on")
    local room = map.rooms[map.current_room_id]
    if room then
      print("[mapper] Room: " .. room.name .. " (id=" .. room.id .. ")")
      local position = room.x ~= nil and room.y ~= nil
        and (room.x .. "," .. room.y .. " layer=" .. tostring(room.layer)) or "unplaced"
      print("[mapper] Position: " .. position)
      print("[mapper] Area: " .. tostring(room.area or "(none)"))
      print("[mapper] Terrain: " .. tostring(room.terrain or "(none)"))
      local note = type(room.user_data) == "table" and room.user_data.note or nil
      print("[mapper] Note: " .. tostring(note or "(none)"))
      print("[mapper] Exits: " .. table.concat(room_exit_labels(room), ", "))
      local conn_count = 0
      for _ in pairs(room.connections) do conn_count = conn_count + 1 end
      print("[mapper] Connections: " .. conn_count)
    end
    local persistence = M.stats()
    if persistence.pending_writes ~= nil then
      print("[mapper] Pending writes: " .. persistence.pending_writes)
      print("[mapper] Dirty: " .. tostring(persistence.dirty))
      print("[mapper] Writer healthy: " .. tostring(persistence.writer_healthy))
      print("[mapper] Commit count: " .. tostring(persistence.commit_count))
    elseif not native_map then
      print("[mapper] Persistence: legacy mapper.json")
    end

  elseif cmd == "resync" then
    print("[mapper] Resync is unnecessary - GMCP exit destinations keep the map in sync")

  elseif cmd == "go" then
    handle_go_command(args)

  elseif cmd == "move" then
    handle_move_command(args)

  elseif cmd == "dig" then
    handle_dig_command(args)

  elseif cmd == "delete" then
    local ok, id_or_err = M.delete_room(args[2])
    if ok then print("[mapper] Deleted room " .. id_or_err)
    else print("[mapper] Could not delete room: " .. tostring(id_or_err)) end

  elseif cmd == "rename" then
    handle_rename_command(args)

  elseif cmd == "area" then
    if not args[2] then print("[mapper] Usage: /map area <area name>")
    else
      local ok, room_or_err = M.set_room_area(table.concat(args, " ", 2))
      if ok then print("[mapper] Area set to " .. room_or_err.area)
      else print("[mapper] Could not set area: " .. tostring(room_or_err)) end
    end

  elseif cmd == "note" then
    handle_note_command(args)

  elseif cmd == "terrain" then
    if not args[2] then print("[mapper] Usage: /map terrain <terrain|--clear>")
    else
      local clear = args[2] == "--clear" and #args == 2
      local terrain = clear and nil or table.concat(args, " ", 2)
      if clear then terrain = nil end
      local ok, room_or_err = M.set_room_terrain(terrain)
      if ok then print(clear and "[mapper] Terrain cleared"
          or "[mapper] Terrain set to " .. tostring(room_or_err.terrain))
      else print("[mapper] Could not set terrain: " .. tostring(room_or_err)) end
    end

  elseif cmd == "unplace" then
    local ok, room_or_err = M.unplace_room(args[2])
    if ok then print("[mapper] Unplaced room " .. room_or_err.id)
    else print("[mapper] Could not unplace room: " .. tostring(room_or_err)) end

  elseif cmd == "link" then
    handle_link_command(args)

  elseif cmd == "unlink" then
    handle_unlink_command(args)

  elseif cmd == "undo" then
    local ok, label_or_err = M.undo()
    if ok then print("[mapper] Undid " .. label_or_err)
    else print("[mapper] " .. tostring(label_or_err)) end

  elseif cmd == "redo" then
    local ok, label_or_err = M.redo()
    if ok then print("[mapper] Redid " .. label_or_err)
    else print("[mapper] " .. tostring(label_or_err)) end

  elseif cmd == "save" then
    local ok, err = M.save()
    if not ok then print("[mapper] Save failed: " .. tostring(err)) end

  elseif cmd == "lock" then
    handle_lock_command(true, args[2])

  elseif cmd == "unlock" then
    handle_lock_command(false, args[2])

  elseif cmd == "weight" then
    handle_weight_command(args[2], args[3])

  elseif cmd == "wp" or cmd == "waypoint" then
    local name = #args > 1 and table.concat(args, " ", 2) or nil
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

  elseif cmd == "vr" then
    ensure_character_context()
    if active_character_key == UNKNOWN_CHARACTER_KEY and not unknown_character_hint_printed then
      print("[mapper] Character name unavailable; shared-ID VR state uses "
        .. "unknown-character. Configure /autologin to scope it per character.")
      unknown_character_hint_printed = true
    end
    if args[2] == "help" then
      print("[mapper] Shared-ID VR fallback detection is best-effort: it requires "
        .. "two consecutive Room.Info name/ID changes observed as moves, with every "
        .. "listed exit resolving to the room's own ID.")
      print("[mapper] Identical same-room frames are neutral. Room.Info.no_explorer "
        .. "is authoritative per frame as integer 0/1; only 1 flags the room.")
      print("[mapper] If no_explorer is missing, the old-server client fallback remains active. "
        .. "Authoritative frames are never added to the learned set.")
      print("[mapper] Learned IDs are suppressed without deleting data; use forget "
        .. "to restore or purge <id> confirm to delete mapper-owned data.")
      print("[mapper] Purge removes the owned row and inbound exits now, but revisiting "
        .. "a neighbour can re-add its MUD-reported exit to that ID. Leave the ID "
        .. "learned/suppressed if it must stay out of the working graph.")
    elseif args[2] == "forget" then
      local id = args[3]
      if not id then
        print("[mapper] Usage: /map vr forget <id>")
      elseif M.forget_shared_id(id) then
        print("[mapper] Forgot shared-id VR room " .. tostring(id))
      else
        print("[mapper] Shared-id VR room not found: " .. tostring(id))
      end
    elseif args[2] == "purge" then
      local id = args[3]
      if not id or args[4] ~= "confirm" then
        print("[mapper] Usage: /map vr purge <id> confirm")
      elseif M.purge_shared_id(id) then
        print("[mapper] Purged owned data for learned shared-id VR room " .. tostring(id))
      else
        print("[mapper] Learned shared-id VR room not found or purge failed: " .. tostring(id))
      end
    else
      local ids = M.shared_id_rooms()
      if #ids == 0 then
        print("[mapper] No learned shared-id VR rooms")
      else
        print("[mapper] Learned shared-id VR rooms: " .. table.concat(ids, ", "))
      end
    end

  elseif cmd == "stats" then
    local s = M.stats()
    print("[mapper] Rooms: " .. s.rooms .. " (" .. s.virtual_rooms .. " virtual)")
    print("[mapper] Connections: " .. s.connections)
    print("[mapper] Waypoints: " .. s.waypoints)
    print("[mapper] Layers: " .. #s.layers)
    print("[mapper] Mapping: always on")
    if s.pending_writes ~= nil then print("[mapper] Pending writes: " .. s.pending_writes) end
    if s.dirty ~= nil then print("[mapper] Dirty: " .. tostring(s.dirty)) end
    if s.writer_healthy ~= nil then
      print("[mapper] Writer healthy: " .. tostring(s.writer_healthy))
    end
    if s.commit_count ~= nil then print("[mapper] Commit count: " .. s.commit_count) end
    if s.store_error then print("[mapper] Last map store error: " .. s.store_error) end
    for path, err in pairs(s.store_errors or {}) do
      print("[mapper] Last " .. path:gsub("_", " ") .. " error: " .. err)
    end
    if not native_map then print("[mapper] " .. store_unavailable_message) end

  elseif cmd == "clear" then
    print("[mapper] Are you sure? Type: /map clear confirm")
    if args[2] == "confirm" then
      M.clear()
    end

  elseif cmd == "find" then
    local pattern = #args > 1 and table.concat(args, " ", 2) or nil
    if not pattern then
      print("[mapper] Usage: /map find <name>")
    else
      local results = sorted_room_matches(M.find(pattern))
      if #results == 0 then
        print("[mapper] No rooms matching '" .. pattern .. "'")
      else
        print("[mapper] Found " .. #results .. " rooms:")
        local find_from_store
        if native_map and type(native_map.path) == "function"
            and map.current_room_id and map.rooms[map.current_room_id] then
          find_from_store = room_store_id(map.current_room_id)
        end
        for i, room in ipairs(results) do
          if i > 10 then
            print("  ... and " .. (#results - 10) .. " more")
            break
          end
          local reachability = ""
          if find_from_store then
            local to_store = room_store_id(room.id)
            local route = to_store and native_route(find_from_store, to_store)
            if route then
              reachability = string.format(" - %d steps, cost %s",
                #(route.steps or {}), tostring(route.cost or "?"))
            else
              reachability = " - unreachable"
            end
          end
          -- Keep the long-standing "name (id=) layer" prefix so existing
          -- users can scan the list as before; area and route data are suffixes.
          print(string.format("  %s (id=%d) %s [area=%s]%s", room.name,
            room.id, room.layer or "unknown", room.area or "unknown", reachability))
        end
        print("[mapper] Use /map go <id> to travel")
      end
    end

  else
    print("[mapper] Commands:")
    print("  /map                    - mapping is always on (GMCP)")
    print("  /map status             - show current room info")
    print("  /map resync             - unnecessary now, kept for old habits")
    print("  /map go <target> [--locked] [--show] - route to waypoint, room id, or name")
    print("  /map move <x> <y> [z] [--force|--spiral] - move the current room")
    print("  /map move <dir> [--force|--spiral] - move it relative to its position")
    print("  /map dig <dir> [name] [--oneway] [--reverse <dir>] [--command <cmd>] [--force|--spiral]")
    print("  /map delete [room_id]  - delete a room and all links")
    print("  /map rename [--id <id>] <name> - rename current or selected room")
    print("  /map area <area name>  - set the current room area")
    print("  /map note [text|--clear] - view, set, or clear the current room note")
    print("  /map terrain <name|--clear> - set or clear terrain")
    print("  /map unplace [room_id] - clear a room position")
    print("  /map link <dir|\"command\"> <id> [--oneway] [--reverse <dir>] [--command <cmd>]")
    print("  /map unlink <dir|\"command\"> [--oneway] [--reverse <dir>]")
    print("  /map undo / redo        - undo or redo the last editor operation")
    print("  /map save               - save now and flush the native map writer")
    print("  /map wp <name>          - set waypoint here")
    print("  /map wps                - list waypoints")
    print("  /map delwp <name>       - delete waypoint")
    print("  /map find <name>        - search rooms by name and show route costs")
    print("  /map lock [dir]         - lock the current room or one of its exits")
    print("  /map unlock [dir]       - unlock the current room or exit")
    print("  /map weight <n> [dir]   - set current room or exit traversal weight")
    print("                           (explicitly edits the shared store, even for foreign rooms)")
    print("  /map virtual/unvirtual  - mark room as virtual")
    print("  /map vr help            - explain conservative VR detection and suppression")
    print("  /map vr                 - list learned shared-id VR rooms for this character")
    print("  /map vr forget <id>     - un-learn and restore a suppressed room")
    print("  /map vr purge <id> confirm - delete owned data for a learned room")
    print("  /map stats              - show map statistics")
    print("  /map clear confirm      - delete all map data")
  end
end

-- roominfo is the sole GMCP Room.* subscriber; mapper reads the snapshot it
-- publishes whenever the room changes.
local function on_roominfo_change(new_room, old_room)
  local roominfo = plugin.get("roominfo")
  if not roominfo or not roominfo.room_id then return end
  local info = type(new_room) == "table" and new_room
    or (roominfo.info and roominfo.info()) or nil
  local rid = info and info.room_id or roominfo.room_id()
  if rid and rid < 0 then return end
  process_room(rid or 0, info and info.room or new_room,
    info and info.exits or (roominfo.exits and roominfo.exits() or {}),
    roominfo.exit_destinations and roominfo.exit_destinations() or {},
    info and info.area or (roominfo.area and roominfo.area() or nil),
    info and (info.raw or info) or nil)
end

local function on_room_move(new_room, old_room)
  if new_room ~= old_room then move_observed = true end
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
  if current.x == nil or current.y == nil then current_is_unmapped = true end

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
    if room.id == map.current_room_id and (current.x == nil or current.y == nil) then
      return center_gx, center_gy
    end
    if room.x == nil or room.y == nil or current.x == nil or current.y == nil then
      return nil, nil
    end
    local gx = center_gx + (room.x - current.x) * 2
    local gy = center_gy + (room.y - current.y) * 2
    return gx, gy
  end

  -- Place rooms
  for id, room in pairs(layer_rooms) do
    local gx, gy = room_to_grid(room)
    if gx and gx >= 1 and gx <= grid_w and gy >= 1 and gy <= grid_h then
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
    for _, exit in ipairs(gx and room.exits or {}) do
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
  return by_name_ignore_list({ name = name })
end

function M.shared_id_rooms()
  ensure_character_context()
  local result = {}
  for ext_id in pairs(shared_id_rooms) do result[#result + 1] = tonumber(ext_id) end
  table.sort(result)
  return result
end

function M.forget_shared_id(room_id)
  if not ensure_character_context() then return false end
  local id = tonumber(room_id)
  if not id or id ~= math.floor(id) then return false end
  local ext_id = tostring(id)
  if not shared_id_rooms[ext_id] then return false end
  shared_id_rooms[ext_id] = nil
  local ok = persist_shared_id_rooms()
  if not ok then
    shared_id_rooms[ext_id] = true
    if not native_map then
      legacy_shared_id_rooms_by_character[active_character_key] = encoded_id_set(shared_id_rooms)
    end
  end
  if not ok then return false end
  if native_map then
    local loaded, err = pcall(hydrate_from_store, active_character_key)
    if not loaded then
      store_write_result("virtual_mark", false, err)
      return false
    end
  else
    rebuild_legacy_working()
  end
  return ok
end

function M.purge_shared_id(room_id)
  if not ensure_character_context() then return false end
  local id = tonumber(room_id)
  if not id or id ~= math.floor(id) then return false end
  local ext_id = tostring(id)
  if not shared_id_rooms[ext_id] then return false end
  local ok, cleanup = cleanup_owned_room(ext_id)
  if not ok then return false end
  apply_owned_cleanup(ext_id, cleanup)
  remove_working_room(id)
  return true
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
    local ext_id = tostring(room_id)
    local store_id, _, resolve_err = resolve_live_store_room(ext_id)
    if resolve_err then
      local _, err, printed = store_write_result("waypoint", false, resolve_err)
      if not printed then
        print("[mapper] Waypoint '" .. name .. "' was not set: " .. tostring(err))
      end
      return false
    end
    if not store_id then
      local written, err, printed = write_room_to_store(room, "waypoint")
      if not written then
        if not printed then
          print("[mapper] Waypoint '" .. name .. "' was not set: " .. tostring(err))
        end
        return false
      end
      store_id = store_id_by_ext[ext_id]
    end
    local ok, result, batch_err = pcall(native_map.batch, function()
      return store_must(native_map.set_waypoint(name, store_id))
    end)
    if not ok or not result then
      local _, err, printed = store_write_result("waypoint", false,
        ok and batch_err or result)
      if not printed then
        print("[mapper] Waypoint '" .. name .. "' was not set: " .. err)
      end
      return false
    end
    advance_store_version()
    store_write_result("waypoint", true)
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
        local _, err, printed = store_write_result("waypoint", false,
          ok and batch_err or result)
        if not printed then
          print("[mapper] Waypoint '" .. name .. "' was not removed: " .. err)
        end
        return false
      end
      advance_store_version()
      store_write_result("waypoint", true)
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
  maybe_activate_native_map()
  return native_map ~= nil
end

function M.store_version()
  return store_write_version
end

function M.store_viewport(room_id, half_x, half_y)
  if not native_map then return nil end
  local ext_id = tostring(room_id)
  local store_id, current, resolve_err = resolve_live_store_room(ext_id)
  if resolve_err then
    last_store_error = tostring(resolve_err)
    return nil
  end
  if not store_id then return nil end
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
    if native_map and not write_room_to_store(room, "virtual_mark") then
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
    if native_map and not write_room_to_store(room, "virtual_mark") then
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
  ensure_character_context()
  if native_map then
    local native_stats, stats_err = native_map.stats()
    if not native_stats then
      store_write_result("clear", false, stats_err)
      return false
    end
    local max_find_pages = math.floor(((native_stats.rooms or 0) + 499) / 500) + 3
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
        if deleted[id] or not expected_ext then return false end
        local stored, get_err = native_map.get_room(id)
        if not stored then
          if get_err then error(get_err, 0) end
          return false
        end
        -- Numeric row IDs are not stable ownership tokens in a shared store.
        -- Validate both the external identity and mapper user_data before delete.
        if stored.ext_id == expected_ext and store_room_owned(stored) then
          store_must(native_map.delete_room(id))
          deleted[id] = true
          return true
        end
        return false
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
      local pages = 0
      while pages < max_find_pages do
        pages = pages + 1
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
        local progress = 0
        for _, entry in ipairs(discovered) do
          if delete_owned(entry.id, entry.ext_id) then progress = progress + 1 end
        end
        if progress == 0 then error("map clear page made no progress", 0) end
        if pages == max_find_pages then error("map clear iteration bound hit", 0) end
      end
      store_must(native_map.meta_set(OWNED_ROOMS_META, nil))
      -- Remove the short-lived numeric-row ownership format used by early
      -- development builds; row IDs are unsafe ownership tokens.
      store_must(native_map.meta_set("plugin.mapper.owned_room_ids", nil))
      store_must(native_map.meta_set("legacy.current_layer", nil))
      store_must(native_map.meta_set("legacy_layers", nil))
      store_must(native_map.meta_set(shared_id_meta_key(active_character_key), nil))
      store_must(native_map.meta_set(LEGACY_SHARED_ID_ROOMS_META, nil))
      -- Keep the one-time check completed: otherwise the untouched old
      -- mapper.json would silently repopulate the map on the next load.
      store_must(native_map.meta_set("plugin.mapper.legacy_imported", "1"))
      return true
    end)
    if not ok or not result then
      store_write_result("clear", false, ok and batch_err or result)
      return false
    end
    advance_store_version()
    store_write_result("clear", true)
    store_id_by_ext, store_ext_by_id = {}, {}
    store_flags_by_ext, stored_room_by_ext, owned_store_ids = {}, {}, {}
    owned_store_exts, persisted_owned_store_exts = {}, {}
    shared_id_rooms = {}
    layer_z = {}
  end
  legacy_all_rooms = {}
  legacy_shared_id_rooms_by_character = {}
  legacy_profile_shared_id_rooms = nil
  map.rooms = {}
  map.current_room_id = nil
  map.current_layer = "default"
  map.waypoints = {}
  undo_stack = {}
  redo_stack = {}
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

  local result = {
    rooms = room_count,
    connections = connection_count,
    virtual_rooms = virtual_count,
    waypoints = waypoint_count,
    layers = layer_list,
    current_layer = map.current_layer,
    current_room_id = map.current_room_id,
    mapping_mode = true,
    store_error = last_store_error,
    store_errors = copy_table(store_errors),
  }
  if native_map and type(native_map.stats) == "function" then
    local ok, native_stats = pcall(native_map.stats)
    if ok and type(native_stats) == "table" then
      for _, key in ipairs({"pending_writes", "commit_count", "dirty", "writer_healthy"}) do
        result[key] = native_stats[key]
      end
    end
  end
  return result
end

-- Force save
function M.save(opts)
  opts = opts or {}
  cancel_autosave()
  local saved, save_err = save_map()
  if not saved then return nil, tostring(save_err) end
  if native_map and type(native_map.flush) == "function" then
    local ok, result, err = pcall(native_map.flush)
    if not ok or not result then
      local message = tostring(ok and err or result or "native map flush failed")
      store_write_result("flush", false, message)
      return nil, message
    end
    poll_async_writer_error()
  end
  if not opts.quiet then print("[mapper] Saved") end
  return true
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
    usage = "/map [status|go <target> [--locked] [--show]|move ...|dig ...|delete [id]|"
      .. "rename ...|area ...|note ...|terrain ...|unplace [id]|link ...|unlink ...|undo|redo|save|wp <name>|wps|"
      .. "delwp <name>|find <name>|lock [dir]|unlock [dir]|weight <n> [dir]|"
      .. "stats|vr [forget <id>|purge <id> confirm]|clear]",
    summary = "Room mapping, pathfinding, and waypoints",
    description = "Tracks GMCP rooms, finds weighted routes, and hands travel to "
      .. "speedwalk. An active speedwalk is never replaced. Room.Info.no_explorer "
      .. "is authoritative per frame as integer 0/1; missing fields use conservative "
      .. "best-effort client-side shared-ID detection.",
    accepts_args = true,
    handler = function(args)
      local words, parse_err = parse_command_line(args)
      if parse_err then print("[mapper] Command failed: " .. parse_err); return end
      local ok, handler_err = pcall(handle_map_command, words)
      if not ok then print("[mapper] Command failed: " .. tostring(handler_err)) end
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
  native_map_resolution_attempted = false
  last_room_snapshot = nil
  undo_stack = {}
  redo_stack = {}
  cancel_autosave()
  json_dirty = false
  load_map()

  -- Register roominfo callback: it is the sole GMCP Room.* subscriber.
  local roominfo = plugin.get("roominfo")
  if roominfo and roominfo.on_room_info then
    roominfo_callback_id = roominfo.on_room_info(on_roominfo_change)
    roominfo_callback_kind = "info"
    if roominfo.on_room_change then
      roominfo_move_callback_id = roominfo.on_room_change(on_room_move)
    end
  elseif roominfo and roominfo.on_room_change then
    roominfo_callback_id = roominfo.on_room_change(on_roominfo_change)
    roominfo_callback_kind = "change"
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

function M.on_disconnect()
  cancel_autosave()
  if native_map then return true end
  local ok, err = M.save({ quiet = true })
  if not ok then print("[mapper] Disconnect save failed: " .. tostring(err)) end
  return ok, err
end

function M.on_unload()
  local saved_legacy = native_map == nil
  local ok, err = M.save({ quiet = true })
  if not ok then print("[mapper] Unload save failed: " .. tostring(err)) end

  -- Unregister roominfo callback
  if roominfo_callback_id then
    local roominfo = plugin.get("roominfo")
    if roominfo_callback_kind == "info" and roominfo and roominfo.off_room_info then
      roominfo.off_room_info(roominfo_callback_id)
    elseif roominfo and roominfo.off_room_change then
      roominfo.off_room_change(roominfo_callback_id)
    end
    roominfo_callback_id = nil
    roominfo_callback_kind = nil
  end
  if roominfo_move_callback_id then
    local roominfo = plugin.get("roominfo")
    if roominfo and roominfo.off_room_change then
      roominfo.off_room_change(roominfo_move_callback_id)
    end
    roominfo_move_callback_id = nil
  end

  unregister_command()

  print(saved_legacy and "[mapper] Saved and unloaded" or "[mapper] Unloaded")
end

return M
