-- Pure-Lua in-memory stand-in for Lera's native map module.
-- It implements the subset used by mapper/mapview with the same argument and
-- result shapes, including resolved external-id exits and atomic batch calls.
-- path() is a deliberately small Dijkstra model of Lera's native graph: each
-- edge costs max(exit.weight, 1) + max(destination.weight, 1), unresolved exits
-- are ignored, and avoid_locked skips exit locks, door 3, and FLAG_LOCKED
-- destination rooms.  The start room remains legal and zero limits are
-- unlimited, matching the public Map API.

local M = {}

local function copy(value, seen)
  if type(value) ~= "table" then return value end
  seen = seen or {}
  if seen[value] then return seen[value] end
  local out = {}
  seen[value] = out
  for k, v in pairs(value) do out[copy(k, seen)] = copy(v, seen) end
  return out
end

local function sorted_keys(t)
  local keys = {}
  for k in pairs(t or {}) do keys[#keys + 1] = k end
  table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
  return keys
end

local function canonical_id(value)
  if type(value) == "string" and value ~= "" then return value end
  if type(value) == "number" and value == math.floor(value)
      and math.abs(value) <= 9007199254740991 then
    return string.format("%.0f", value)
  end
  return nil
end

function M.new(opts)
  opts = opts or {}
  local api = {
    FLAG_VIRTUAL = 1,
    FLAG_LOCKED = 2,
    NULL = {},
    _calls = {
      import_legacy = 0, rooms_in_box = 0, neighbourhood = 0,
      get_room = 0, upsert_room = 0, update_room = 0, set_position = 0,
      exits = 0, add_exit = 0, remove_exit = 0, delete_room = 0,
      path = 0, batch = 0, flush = 0, last_error = 0,
    },
  }
  local writer_error = opts.last_error
  local state = {
    next_room = 1,
    next_exit = 1,
    rooms = {},
    by_ext = {},
    exits = {},
    waypoints = {},
    meta = {},
    legacy = opts.legacy,
  }

  local function resolve_exit(e)
    local out = copy(e)
    if not out.to and out.to_ext_id then out.to = state.by_ext[out.to_ext_id] end
    if out.to and not out.to_ext_id and state.rooms[out.to] then
      out.to_ext_id = state.rooms[out.to].ext_id
    end
    return out
  end

  local function room_result(room, exit_array)
    if not room then return nil end
    local out = copy(room)
    if exit_array then
      out.exits = {}
      for _, dir in ipairs(sorted_keys(state.exits[room.id])) do
        local e = resolve_exit(state.exits[room.id][dir])
        e.dir = dir
        out.exits[#out.exits + 1] = e
      end
    else
      out.exits = {}
      for dir, raw in pairs(state.exits[room.id] or {}) do
        local e = resolve_exit(raw)
        e.dir = nil
        out.exits[dir] = e
      end
    end
    return out
  end

  local function query_exit_result(raw, dir)
    local exit = resolve_exit(raw)
    return {
      dir = dir,
      to = exit.to,
      to_ext_id = exit.to_ext_id,
      command = exit.command,
      weight = exit.weight or 1,
      locked = exit.locked or false,
      door = exit.door or 0,
    }
  end

  -- api_map.c's map_fill_query_room intentionally returns a smaller shape
  -- than get_room: no timestamps, weights, descriptions or user_data.
  local function query_room_result(room, distance)
    local out = {
      id = room.id,
      ext_id = room.ext_id,
      name = room.name,
      area = room.area,
      x = room.x,
      y = room.y,
      z = room.z,
      terrain = room.terrain,
      flags = room.flags or 0,
      exits = {},
    }
    if distance ~= nil then out.distance = distance end
    for _, dir in ipairs(sorted_keys(state.exits[room.id])) do
      out.exits[#out.exits + 1] = query_exit_result(state.exits[room.id][dir], dir)
    end
    return out
  end

  local function apply_room_fields(room, fields, creating)
    local nullable = {
      ext_id = true, description = true, desc_hash = true, area = true,
      x = true, y = true, z = true, terrain = true, user_data = true,
      first_seen = true, last_seen = true,
    }
    for k, v in pairs(fields) do
      if k ~= "id" and k ~= "exits" then
        if v == api.NULL and nullable[k] then
          room[k] = nil
        elseif v ~= api.NULL then
          room[k] = copy(v)
        end
      end
    end
    if creating then
      room.flags = room.flags or 0
      room.weight = room.weight or 1
    end
  end

  function api.add_room(fields)
    assert(type(fields) == "table" and type(fields.name) == "string",
      "map.add_room requires name")
    if fields.ext_id and state.by_ext[fields.ext_id] then
      return nil, "duplicate map room external id"
    end
    local id
    if opts.reuse_room_ids then
      -- SQLite INTEGER PRIMARY KEY without AUTOINCREMENT chooses one above the
      -- current maximum, so deleting the top row makes that ID reusable.
      id = 1
      for existing_id in pairs(state.rooms) do
        if existing_id >= id then id = existing_id + 1 end
      end
    else
      id = state.next_room
      state.next_room = id + 1
    end
    local room = { id = id }
    apply_room_fields(room, fields, true)
    state.rooms[id] = room
    state.exits[id] = {}
    if room.ext_id then state.by_ext[room.ext_id] = id end
    return id
  end

  function api.upsert_room(fields)
    api._calls.upsert_room = api._calls.upsert_room + 1
    assert(type(fields) == "table" and type(fields.ext_id) == "string",
      "map.upsert_room requires ext_id")
    assert(type(fields.name) == "string", "map.upsert_room requires name")
    local id = state.by_ext[fields.ext_id]
    if id then
      apply_room_fields(state.rooms[id], fields, false)
      return id, false
    end
    id = assert(api.add_room(fields))
    return id, true
  end

  function api.update_room(id, fields)
    api._calls.update_room = api._calls.update_room + 1
    local room = state.rooms[id]
    if not room then return nil, "unknown map room" end
    local old_ext = room.ext_id
    apply_room_fields(room, fields, false)
    if old_ext ~= room.ext_id then
      if old_ext then state.by_ext[old_ext] = nil end
      if room.ext_id then state.by_ext[room.ext_id] = id end
    end
    return true
  end

  function api.get_room(id)
    api._calls.get_room = api._calls.get_room + 1
    return room_result(state.rooms[id], false)
  end

  function api.room_by_ext(ext_id)
    return state.by_ext[ext_id]
  end

  function api.delete_room(id)
    api._calls.delete_room = api._calls.delete_room + 1
    local room = state.rooms[id]
    if not room then return nil, "unknown map room" end
    if room.ext_id then state.by_ext[room.ext_id] = nil end
    state.rooms[id] = nil
    state.exits[id] = nil
    for _, exits in pairs(state.exits) do
      for _, e in pairs(exits) do
        if e.to == id then e.to = nil end
      end
    end
    for name, rid in pairs(state.waypoints) do
      if rid == id then state.waypoints[name] = nil end
    end
    return true
  end

  function api.set_position(id, x, y, z)
    api._calls.set_position = api._calls.set_position + 1
    local room = state.rooms[id]
    if not room then return nil, "unknown map room" end
    room.x, room.y, room.z = x, y, z
    return true
  end

  function api.clear_position(id)
    local room = state.rooms[id]
    if not room then return nil, "unknown map room" end
    room.x, room.y, room.z = nil, nil, nil
    return true
  end

  function api.add_exit(from_id, dir, fields)
    api._calls.add_exit = api._calls.add_exit + 1
    local room = state.rooms[from_id]
    if not room then return nil, "unknown map room" end
    fields = fields or {}
    if fields.to and (fields.to_ext or fields.to_ext_id) then
      error("map exit accepts only one of to and to_ext")
    end
    local existing = state.exits[from_id][dir]
    local e = existing or {
      id = state.next_exit, from = from_id, weight = 1, locked = false, door = 0,
    }
    if not existing then state.next_exit = state.next_exit + 1 end
    if fields.to == api.NULL then
      e.to, e.to_ext_id = nil, nil
    elseif fields.to ~= nil then
      e.to = fields.to
      e.to_ext_id = state.rooms[fields.to] and state.rooms[fields.to].ext_id or nil
    end
    local to_ext = fields.to_ext
    if to_ext == nil then to_ext = fields.to_ext_id end
    if to_ext == api.NULL then
      e.to, e.to_ext_id = nil, nil
    elseif to_ext ~= nil then
      e.to_ext_id = to_ext
      e.to = nil
    end
    for _, k in ipairs({"command", "weight", "locked", "door", "user_data"}) do
      if fields[k] == api.NULL then e[k] = nil
      elseif fields[k] ~= nil then e[k] = copy(fields[k]) end
    end
    state.exits[from_id][dir] = e
    return e.id
  end

  function api.remove_exit(from_id, dir)
    api._calls.remove_exit = api._calls.remove_exit + 1
    if not state.rooms[from_id] then return nil, "unknown map room" end
    local removed = state.exits[from_id][dir] ~= nil
    state.exits[from_id][dir] = nil
    return removed
  end

  function api.exits(id)
    api._calls.exits = api._calls.exits + 1
    if not state.rooms[id] then return nil, "unknown map room" end
    local out = {}
    for _, dir in ipairs(sorted_keys(state.exits[id])) do
      local e = resolve_exit(state.exits[id][dir])
      e.dir = dir
      out[#out + 1] = e
    end
    return out
  end

  local function positive_integer(value, label)
    assert(type(value) == "number" and value > 0 and value == math.floor(value),
      label .. " must be a positive integer")
    return value
  end

  local function nonnegative_integer(value, label)
    assert(type(value) == "number" and value >= 0 and value == math.floor(value),
      label .. " must be a non-negative integer")
    return value
  end

  function api.set_room_weight(id, weight)
    positive_integer(id, "room id")
    positive_integer(weight, "weight")
    local room = state.rooms[id]
    if not room then return nil, "unknown map room" end
    room.weight = weight
    return true
  end

  function api.set_room_locked(id, locked)
    positive_integer(id, "room id")
    assert(type(locked) == "boolean", "locked must be a boolean")
    local room = state.rooms[id]
    if not room then return nil, "unknown map room" end
    local flags = room.flags or 0
    local present = flags % 4 >= api.FLAG_LOCKED
    if locked and not present then flags = flags + api.FLAG_LOCKED end
    if not locked and present then flags = flags - api.FLAG_LOCKED end
    room.flags = flags
    return true
  end

  function api.set_exit_weight(from_id, dir, weight)
    positive_integer(from_id, "room id")
    assert(type(dir) == "string", "direction must be a string")
    positive_integer(weight, "weight")
    if not state.rooms[from_id] then return nil, "unknown map room" end
    local exit = state.exits[from_id][dir]
    if not exit then return nil, "unknown map exit" end
    exit.weight = weight
    return true
  end

  function api.set_exit_locked(from_id, dir, locked)
    positive_integer(from_id, "room id")
    assert(type(dir) == "string", "direction must be a string")
    assert(type(locked) == "boolean", "locked must be a boolean")
    if not state.rooms[from_id] then return nil, "unknown map room" end
    local exit = state.exits[from_id][dir]
    if not exit then return nil, "unknown map exit" end
    exit.locked = locked
    return true
  end

  function api.path(from_id, to_id, path_opts)
    api._calls.path = api._calls.path + 1
    positive_integer(from_id, "from id")
    positive_integer(to_id, "to id")
    if path_opts ~= nil then assert(type(path_opts) == "table", "options must be a table") end
    path_opts = path_opts or {}
    local avoid_locked = path_opts.avoid_locked
    if avoid_locked == nil then avoid_locked = true
    else assert(type(avoid_locked) == "boolean", "avoid_locked must be a boolean") end
    local max_cost = path_opts.max_cost or 0
    local max_steps = path_opts.max_steps or 0
    nonnegative_integer(max_cost, "max_cost")
    nonnegative_integer(max_steps, "max_steps")
    if not state.rooms[from_id] then return nil, "unknown from room" end
    if not state.rooms[to_id] then return nil, "unknown to room" end
    if from_id == to_id then
      return { steps = {}, dirs = {}, rooms = {from_id}, cost = 0 }
    end

    local function state_key(id, steps)
      return max_steps == 0 and tostring(id) or (tostring(id) .. ":" .. steps)
    end
    local queue = {{ id = from_id, cost = 0, dirs = {}, steps = {}, rooms = {from_id} }}
    local best = {[state_key(from_id, 0)] = 0}
    while #queue > 0 do
      table.sort(queue, function(a, b)
        if a.cost ~= b.cost then return a.cost < b.cost end
        if #a.steps ~= #b.steps then return #a.steps < #b.steps end
        return a.id < b.id
      end)
      local current = table.remove(queue, 1)
      if current.cost == best[state_key(current.id, #current.steps)] then
        if current.id == to_id then
          return { steps = current.steps, dirs = current.dirs,
            rooms = current.rooms, cost = current.cost }
        end
        if max_steps == 0 or #current.steps < max_steps then
          for _, dir in ipairs(sorted_keys(state.exits[current.id])) do
            local raw = state.exits[current.id][dir]
            local exit = resolve_exit(raw)
            local destination = exit.to and state.rooms[exit.to] or nil
            local room_locked = destination
              and ((destination.flags or 0) % 4 >= api.FLAG_LOCKED)
            local blocked = avoid_locked and (exit.locked or exit.door == 3 or room_locked)
            if destination and not blocked then
              local next_cost = current.cost + math.max(exit.weight or 1, 1)
                + math.max(destination.weight or 1, 1)
              local next_key = state_key(exit.to, #current.steps + 1)
              if (max_cost == 0 or next_cost <= max_cost)
                  and (best[next_key] == nil or next_cost < best[next_key]) then
                best[next_key] = next_cost
                local dirs, steps, rooms = copy(current.dirs), copy(current.steps),
                  copy(current.rooms)
                dirs[#dirs + 1] = dir
                steps[#steps + 1] = exit.command and exit.command ~= ""
                  and exit.command or dir
                rooms[#rooms + 1] = exit.to
                queue[#queue + 1] = { id = exit.to, cost = next_cost,
                  dirs = dirs, steps = steps, rooms = rooms }
              end
            end
          end
        end
      end
    end
    return nil
  end

  function api.incoming(id)
    if not state.rooms[id] then return nil, "unknown map room" end
    local out = {}
    for from, exits in pairs(state.exits) do
      for dir, raw in pairs(exits) do
        local e = resolve_exit(raw)
        if e.to == id then out[#out + 1] = { from = from, dir = dir } end
      end
    end
    table.sort(out, function(a, b)
      return a.from < b.from or (a.from == b.from and a.dir < b.dir)
    end)
    return out
  end

  function api.neighbourhood(id, steps, query_opts)
    api._calls.neighbourhood = api._calls.neighbourhood + 1
    if not state.rooms[id] then return nil, "unknown map room" end
    query_opts = query_opts or {}
    local max_rooms = query_opts.max_rooms or 2000
    local queue, head = {{ id, 0 }}, 1
    local seen, found = {[id] = true}, {}
    while head <= #queue do
      local item = queue[head]
      head = head + 1
      found[#found + 1] = item
      if item[2] < steps then
        local next_ids = {}
        for _, raw in pairs(state.exits[item[1]] or {}) do
          local e = resolve_exit(raw)
          if e.to then next_ids[e.to] = true end
        end
        if query_opts.both_ways then
          for _, incoming in ipairs(api.incoming(item[1])) do next_ids[incoming.from] = true end
        end
        local ordered = sorted_keys(next_ids)
        table.sort(ordered)
        for _, next_id in ipairs(ordered) do
          if not seen[next_id] then
            seen[next_id] = true
            queue[#queue + 1] = { next_id, item[2] + 1 }
          end
        end
      end
    end
    table.sort(found, function(a, b)
      return a[2] < b[2] or (a[2] == b[2] and a[1] < b[1])
    end)
    local truncated = #found > max_rooms
    local rooms = {}
    for i = 1, math.min(#found, max_rooms) do
      rooms[i] = query_room_result(state.rooms[found[i][1]], found[i][2])
    end
    return { rooms = rooms, truncated = truncated }
  end

  function api.rooms_in_box(area, x1, y1, z1, x2, y2, z2, query_opts)
    api._calls.rooms_in_box = api._calls.rooms_in_box + 1
    local area_exists = false
    for _, room in pairs(state.rooms) do if room.area == area then area_exists = true end end
    if not area_exists then return nil, "unknown map area" end
    local minx, maxx = math.min(x1, x2), math.max(x1, x2)
    local miny, maxy = math.min(y1, y2), math.max(y1, y2)
    local all_z = z1 == nil and z2 == nil
    local minz, maxz
    if not all_z then minz, maxz = math.min(z1, z2), math.max(z1, z2) end
    local rooms = {}
    for _, room in pairs(state.rooms) do
      if room.area == area and room.x and room.y and room.z
          and room.x >= minx and room.x <= maxx
          and room.y >= miny and room.y <= maxy
          and (all_z or (room.z >= minz and room.z <= maxz)) then
        rooms[#rooms + 1] = query_room_result(room)
      end
    end
    table.sort(rooms, function(a, b)
      if a.z ~= b.z then return a.z < b.z end
      if a.x ~= b.x then return a.x < b.x end
      if a.y ~= b.y then return a.y < b.y end
      return a.id < b.id
    end)
    local limit = (query_opts and query_opts.max_rooms) or 2000
    local truncated = #rooms > limit
    while #rooms > limit do rooms[#rooms] = nil end
    return { rooms = rooms, truncated = truncated }
  end

  function api.find(filters)
    filters = filters or {}
    local out = {}
    local needle = filters.name and filters.name:lower()
    for id, room in pairs(state.rooms) do
      local name_ok = not needle or (filters.exact
        and room.name:lower() == needle or not filters.exact
        and room.name:lower():find(needle, 1, true))
      if name_ok and (not filters.ext_id or room.ext_id == filters.ext_id)
          and (not filters.area or room.area == filters.area) then
        out[#out + 1] = { id = id, name = room.name, area = room.area }
      end
    end
    table.sort(out, function(a, b) return a.id < b.id end)
    local limit = filters.limit or 50
    while #out > limit do out[#out] = nil end
    return out
  end

  function api.areas()
    local names = {}
    for _, room in pairs(state.rooms) do if room.area then names[room.area] = true end end
    local out, id = {}, 1
    for _, name in ipairs(sorted_keys(names)) do
      local count = 0
      for _, room in pairs(state.rooms) do if room.area == name then count = count + 1 end end
      out[#out + 1] = { id = id, name = name, rooms = count }
      id = id + 1
    end
    return out
  end

  function api.area_rooms(area)
    local name = area
    if type(area) == "number" then
      local entry = api.areas()[area]
      name = entry and entry.name
    end
    local out = {}
    for id, room in pairs(state.rooms) do if room.area == name then out[#out + 1] = id end end
    table.sort(out)
    return out
  end

  function api.set_waypoint(name, id)
    if not state.rooms[id] then return nil, "unknown map room" end
    state.waypoints[name] = id
    return true
  end
  function api.get_waypoint(name) return state.waypoints[name] end
  function api.list_waypoints() return copy(state.waypoints) end
  function api.delete_waypoint(name) state.waypoints[name] = nil; return true end
  function api.meta_get(key) return state.meta[key] end
  function api.meta_set(key, value) state.meta[key] = value; return true end

  function api.batch(fn)
    api._calls.batch = api._calls.batch + 1
    local before = copy(state)
    local result = { pcall(fn) }
    if not result[1] then
      state = before
      error(result[2], 0)
    end
    return unpack(result, 2)
  end

  -- Native mutations succeed once accepted into the ordered writer queue.
  -- Durability failures surface later through last_error()/flush().
  function api.last_error()
    api._calls.last_error = api._calls.last_error + 1
    return writer_error
  end

  function api.flush()
    api._calls.flush = api._calls.flush + 1
    if writer_error then return nil, writer_error end
    return true
  end

  function api._set_last_error(value)
    writer_error = value
  end

  local function legacy_layers(data)
    local per_area = {}
    for key, room in pairs(data.rooms or {}) do
      if type(room) == "table" and (canonical_id(room.id) or canonical_id(key)) then
        local area = type(room.area) == "string" and room.area or ""
        local layer = type(room.layer) == "string" and room.layer or "default"
        per_area[area] = per_area[area] or {}
        per_area[area][layer] = true
      end
    end
    local out = {}
    for area, names in pairs(per_area) do
      out[area] = { default = 0 }
      local next_z = 1
      for _, name in ipairs(sorted_keys(names)) do
        if name ~= "default" then out[area][name], next_z = next_z, next_z + 1 end
      end
    end
    return out
  end

  function api.import_legacy(data)
    api._calls.import_legacy = api._calls.import_legacy + 1
    data = data or state.legacy
    if type(data) ~= "table" then return nil, "legacy mapper data is unavailable" end
    local counts = { rooms = 0, exits = 0, stubs = 0, waypoints = 0, skipped = 0 }
    local layers = legacy_layers(data)
    local winners = {}
    for _, key in ipairs(sorted_keys(data.rooms or {})) do
      local room = data.rooms[key]
      if type(room) ~= "table" then counts.skipped = counts.skipped + 1
      else
        local ext = canonical_id(room.id) or canonical_id(key)
        if not ext then counts.skipped = counts.skipped + 1
        elseif not winners[ext] then winners[ext] = key
        else counts.skipped = counts.skipped + 1 end
      end
    end
    local imported = {}
    for ext, key in pairs(winners) do
      local old = data.rooms[key]
      local area = type(old.area) == "string" and old.area or nil
      local layer = type(old.layer) == "string" and old.layer or "default"
      local fields = {
        ext_id = ext, name = old.name or "Unknown", area = area,
        x = tonumber(old.x) or 0, y = tonumber(old.y) or 0,
        z = layers[area or ""][layer] or 0,
        flags = old.virtual and api.FLAG_VIRTUAL or 0,
        last_seen = tonumber(old.last_seen) or 0,
      }
      local id = state.by_ext[ext]
      if not id then
        fields.user_data = { legacy = { layer = layer } }
        for k, v in pairs(old) do
          if not ({id=true,name=true,area=true,exits=true,connections=true,x=true,y=true,
                   layer=true,virtual=true,last_seen=true})[k] then
            fields.user_data.legacy[k] = copy(v)
          end
        end
        id = assert(api.upsert_room(fields))
      end
      imported[ext] = id
      counts.rooms = counts.rooms + 1
    end
    for ext, key in pairs(winners) do
      local old, id = data.rooms[key], imported[ext]
      local seen = {}
      for dir, dest in pairs(old.connections or {}) do
        local target = canonical_id(dest)
        if target then
          local existing = state.exits[id][dir]
          local resolved = existing and resolve_exit(existing) or nil
          if not resolved or (not resolved.to and not resolved.to_ext_id) then
            api.add_exit(id, dir, { to_ext = target })
          end
          counts.exits = counts.exits + 1
        else counts.skipped = counts.skipped + 1 end
        seen[dir] = true
      end
      for _, dir in ipairs(old.exits or {}) do
        if type(dir) == "string" and not seen[dir] then
          if not state.exits[id][dir] then api.add_exit(id, dir, {}) end
          counts.exits, counts.stubs = counts.exits + 1, counts.stubs + 1
        end
      end
    end
    for name, ext in pairs(data.waypoints or {}) do
      local id = imported[canonical_id(ext)]
      if type(name) == "string" and id then
        api.set_waypoint(name, id); counts.waypoints = counts.waypoints + 1
      else counts.skipped = counts.skipped + 1 end
    end
    state.meta.legacy_layers = "fake-json"
    if type(data.current_layer) == "string" then
      state.meta["legacy.current_layer"] = data.current_layer
    end
    return counts
  end

  function api.stats()
    local rooms, exits, areas = 0, 0, {}
    for _, room in pairs(state.rooms) do rooms = rooms + 1; if room.area then areas[room.area] = true end end
    for _, room_exits in pairs(state.exits) do for _ in pairs(room_exits) do exits = exits + 1 end end
    local area_count = 0
    for _ in pairs(areas) do area_count = area_count + 1 end
    return { rooms = rooms, exits = exits, areas = area_count, schema_version = 1,
      load_ms = 0, graph_bytes = 1, path = ":memory:" }
  end

  return api
end

return M
