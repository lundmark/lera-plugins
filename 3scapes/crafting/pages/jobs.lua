-- Jobs page: building construction, masterwork queue, typed production
-- queues, and finished items waiting to be collected (Craft.Jobs). Every
-- timer here is an absolute `due` epoch from the server; the countdown is
-- computed fresh on every render (init.lua's 1s timer keeps the popup
-- redrawing while it's open, so this reads live even with no new GMCP frame).
local pagelib = require("pagelib")
local production = require("production")
local recipe_inputs = require("recipe_inputs")
local state = require("state")

local C = pagelib.C
local M = {}
local REALMS = { "chaos", "fantasy", "science" }

local function queue_batches(add, width, items)
  local previous, count
  local function flush()
    if not previous then return end
    local label = count > 1 and (count .. " x " .. previous) or previous
    add(pagelib.trunc("    " .. C.dim .. "+ " .. pagelib.RESET .. label, width))
  end
  for item in (items or ""):gmatch("[^,]+") do
    item = item:match("^%s*(.-)%s*$")
    if item == previous then
      count = count + 1
    else
      flush()
      previous, count = item, 1
    end
  end
  flush()
end

-- The catalogue supplies the realm and required building tier. Known recipes
-- supply costs and names. Only exact production matches become cmake actions.
local function realm_buildings(s, realm, tiers, queues)
  local buildings = {}
  for _, recipe in ipairs(s.recipes_catalogue[realm] or {}) do
    local building = recipe.building
    if building and recipe.name and (tiers[building] or queues[building]) then
      local group = buildings[building] or { recipe_tiers = {}, recipes = {} }
      buildings[building] = group
      group.is_production = group.is_production or recipe.production == 1
      group.recipe_tiers[recipe.name] = recipe.tier or 0
    end
  end

  for _, recipe in ipairs(s.recipes_known[realm] or {}) do
    local group = buildings[recipe.building]
    local tier = group and group.recipe_tiers[recipe.name]
    if tier and production.is_recipe(recipe) then
      group.is_production = true
      group.recipes[#group.recipes + 1] = { recipe = recipe, tier = tier }
    end
  end

  local names = {}
  for name, group in pairs(buildings) do
    -- Owned refinery catalogue entries are not typed production jobs.
    if queues[name] or group.is_production then names[#names + 1] = name end
    table.sort(group.recipes, function(a, b)
      return pagelib.recipe_rank_less(a.recipe, b.recipe)
    end)
  end
  table.sort(names)
  return names, buildings
end

local function draw_attention(lines, actions, width, s)
  local rows, buttons = {}, {}
  for _, q in ipairs(s.queues) do
    if q.stalled == 1 then
      local missing = q.shortfall and q.shortfall ~= "" and q.shortfall or "materials"
      rows[#rows + 1] = { q.building or "?", C.bright_red .. "Missing " .. missing .. pagelib.RESET }
      buttons[#rows] = { { label = "Inventory", page = "inventory" },
        { label = "Refinery", page = "refinery" } }
    end
  end
  local idle = production.empty_stations(s)
  if #rows == 0 and #idle == 0 then return end
  local function add(line) lines[#lines + 1] = line end
  add(pagelib.header(width, "Needs Attention"))
  if #rows > 0 then
    pagelib.add_table(lines, width, {
      { title = "Stalled building", w = 23 }, { title = "Why it stopped", w = "*" },
      { title = "Open", w = 25 },
    }, rows, actions, buttons)
  end
  if #idle > 0 then
    add(pagelib.header(width, "Idle Buildings (" .. #idle .. ")"))
    pagelib.add_table(lines, width, {
      { title = "Nothing queued", w = 23 }, { title = "Repeat status", w = "*" },
    }, idle)
  end
  add("")
end

-- Active seconds as "1h 30m": the Dismantler's clock only runs while the
-- player is online, so this is not a countdown to a time of day.
local function active_time(secs)
  local h, m = math.floor(secs / 3600), math.floor((secs % 3600) / 60)
  if h > 0 and m > 0 then return h .. "h " .. m .. "m" end
  if h > 0 then return h .. "h" end
  return math.max(m, 1) .. "m"
end

local QUALITY = { "junk", "poor", "fair", "good", "fine", "superb" }

-- "[####......] fair": the queue's average band (x10, 0-50) as ten cells.
local function quality_bar(q10)
  local fill = math.max(0, math.min(10, math.floor(q10 / 5)))
  local word = QUALITY[math.min(6, math.floor((q10 + 5) / 10) + 1)]
  return "[" .. string.rep("#", fill) .. string.rep(".", 10 - fill) .. "] " .. word
end

-- The Dismantler in the Crafting Hall: how many pieces are in, their
-- average quality, how long it all takes, the piece at work, the trays.
local function draw_dismantler(lines, actions, width, s)
  local function add(text) lines[#lines + 1] = text end
  local working, tray
  for _, row in ipairs(s.dismantler) do
    if row.ready == 1 then tray = row else working = row end
  end
  local queued = s.dismantler_queued > 0 and s.dismantler_queued or (working and 1 or 0)

  add(pagelib.header(width, "Dismantler"))
  add(pagelib.kv(width, "Pieces:", s.dismantler_slots > 0
    and (queued .. " of " .. s.dismantler_slots) or tostring(queued)))
  if working then
    add(pagelib.kv(width, "Quality:", quality_bar(s.dismantler_quality)))
    add(pagelib.kv(width, "Done in:", "about " .. active_time(s.dismantler_eta) .. " online"))
    add(pagelib.kv(width, "Chewing:", (working.name or "something") .. " ("
      .. active_time(tonumber(working.left) or 0) .. " left)"))
  else
    add(pagelib.trunc("  " .. C.dim .. "Empty. Feed it loot in the Crafting Hall:" .. pagelib.RESET,
      width))
    add(pagelib.trunc("  " .. C.dim .. "dismantle <item> or dismantle all [from <bag>]"
      .. pagelib.RESET, width))
  end
  if tray then
    add(pagelib.kv(width, "Trays:", tray.name or ""))
    if tray.out and tray.out ~= "" then
      -- Wrapped at the commas, never cut: the trays can hold many materials.
      local line = ""
      for part in (tray.out .. ", "):gmatch("(.-), ") do
        local next_line = line == "" and part or (line .. ", " .. part)
        if line ~= "" and #next_line + 4 > width then
          add("    " .. C.bright_green .. line .. "," .. pagelib.RESET)
          next_line = part
        end
        line = next_line
      end
      add("    " .. C.bright_green .. line .. pagelib.RESET)
    else
      add("    " .. C.dim .. "nothing worth saving" .. pagelib.RESET)
    end
    pagelib.action_row(lines, actions, width, { { label = "Collect", command = "dismantle collect" } },
      "in the Crafting Hall")
  end
  add("")
end

local function funding_text(build)
  local global = build.global == 1
  local token = type(build.token) == "string" and build.token or "tier"
  local realm = build.realm
  if type(realm) == "string" and realm ~= "" and not token:lower():find(realm:lower(), 1, true) then
    token = token .. " " .. realm
  end
  local unit = global and "tokens" or token .. " tokens"
  if type(build.shortfall) == "number" and build.shortfall >= 0 then
    if build.shortfall == 0 then return "Funded, waiting to start" end
    local scope = global and " across realms" or ""
    return pagelib.fmt_num(build.shortfall) .. " " .. unit .. " left" .. scope
  end
  -- Older servers report the base cost without the player's balance.
  if type(build.need) ~= "number" then return "-" end
  return "Base cost: " .. pagelib.fmt_num(build.need) .. " " .. unit
    .. (global and " per realm" or "")
end

function M.lines(width)
  width = pagelib.page_width(width)
  local s = state.get()
  local stock = recipe_inputs.stock(s.materials)
  local lines, actions = {}, {}
  local function add(text) lines[#lines + 1] = text end
  local function action(label, command, detail)
    pagelib.action_row(lines, actions, width, { { label = label, command = command } }, detail)
  end

  if #s.ready > 0 then
    add(pagelib.header(width, "Ready to Collect", C.bright_green))
    action("Collect all", "ccollect", #s.ready .. " finished")
    local rows, details = {}, {}
    for _, item in ipairs(s.ready) do
      rows[#rows + 1] = { item.name or "item", item.quality or "-", pagelib.job_time(item.expires) }
      details[#rows] = { hover = "A finished item in your crafting outbox. Collect it before its timer "
        .. "runs out or the MUD reboots. You need room to carry it." }
    end
    pagelib.add_table(lines, width, {
      { title = "Item", w = "*" }, { title = "Quality", w = 10 }, { title = "Expires in", w = 13 },
    }, rows, actions, details)
    add("")
  end

  local queues, tiers, shown, realms = {}, {}, {}, {}
  for _, q in ipairs(s.queues) do if q.building then queues[q.building] = q end end
  for _, b in ipairs(s.buildings) do if b.name then tiers[b.name] = b.tier end end
  for _, realm in ipairs(REALMS) do
    local names, buildings = realm_buildings(s, realm, tiers, queues)
    realms[realm] = { names = names, buildings = buildings }
  end
  draw_attention(lines, actions, width, s)

  if #s.builds > 0 then
    local sorted = {}
    for _, b in ipairs(s.builds) do sorted[#sorted + 1] = b end
    table.sort(sorted, function(a, b) return (a.building or "") < (b.building or "") end)
    add(pagelib.header(width, "Under Construction", C.bright_cyan))
    local rows = {}
    for _, b in ipairs(sorted) do
      rows[#rows + 1] = { pagelib.building_label(b.building or "?", s.building_types),
        b.tier or "-", pagelib.job_time(b.due, b.duration, s.jobs_clock) }
    end
    pagelib.add_table(lines, width, {
      { title = "Building", w = "*" }, { title = "Target tier", w = 12 }, { title = "Completion", w = 32 },
    }, rows)
    add("")
  end

  if #s.pending_builds > 0 then
    local sorted = {}
    for _, b in ipairs(s.pending_builds) do sorted[#sorted + 1] = b end
    table.sort(sorted, function(a, b) return (a.building or "") < (b.building or "") end)
    add(pagelib.header(width, "Awaiting Funding"))
    local rows = {}
    for _, b in ipairs(sorted) do
      rows[#rows + 1] = { pagelib.building_label(b.building or "?", s.building_types),
        b.tier or "-", funding_text(b) }
    end
    pagelib.add_table(lines, width, {
      { title = "Building", w = "*" }, { title = "Target tier", w = 12 }, { title = "Funding", w = 36 },
    }, rows)
    add("")
  end

  if #s.masterwork > 0 then
    add(pagelib.header(width, "Masterwork Queue"))
    local rows = {}
    for _, mw in ipairs(s.masterwork) do
      rows[#rows + 1] = { mw.name or "item", mw.target or "-", pagelib.job_time(mw.due, mw.duration, s.jobs_clock) }
    end
    pagelib.add_table(lines, width, {
      { title = "Item", w = "*" }, { title = "Target level", w = 13 }, { title = "Completion", w = 32 },
    }, rows)
    add("")
  end

  draw_dismantler(lines, actions, width, s)

  add(pagelib.header(width, "Production"))
  add(pagelib.kv(width, "Total queued:", pagelib.meter(s.queue_total, s.queue_cap, 33)))

  local function draw_queue(q)
    if not q then
      add(pagelib.trunc("  " .. C.dim .. "Idle" .. pagelib.RESET, width))
      return
    end
    if q.current_id and q.current_id ~= "" then
      pagelib.add_table(lines, width, {
        { title = "In production", w = "*" }, { title = "Completion", w = 32 },
      }, { { q.current_name or q.current_id, pagelib.job_time(q.current_due, q.current_duration, s.jobs_clock) } })
    elseif q.stalled == 1 then
      add(pagelib.trunc("  " .. C.bright_red .. "Stalled: missing "
        .. (q.shortfall and q.shortfall ~= "" and q.shortfall or "materials")
        .. pagelib.RESET, width))
    else
      add(pagelib.trunc("  " .. C.dim .. "Waiting to start" .. pagelib.RESET, width))
    end
    queue_batches(add, width, q.items)
  end

  local function draw_building(name, group)
    local q, tier = queues[name], tiers[name] or 0
    local building_arg = pagelib.command_arg(name)
    add(pagelib.header(width, name, C.bright_cyan))
    if q then add(pagelib.kv(width, "Queue:", pagelib.meter(q.depth, q.cap, 33))) end
    draw_queue(q)
    if q and (q.depth or 0) > 0 and building_arg then
      pagelib.action_row(lines, actions, width, {
        { label = "Clear queue", hover = "Removes waiting jobs after confirmation. Work already started continues.",
          menu = { title = name, items = {
          { label = "Keep queued items", value = false },
          { label = "Remove all pending items", value = "cmake cancel " .. building_arg },
        } } },
      })
    end
    local rows, recipe_buttons = {}, {}
    for _, row in ipairs(group.recipes) do
      local recipe = row.recipe
      local base = (recipe.time or 0) > 0 and (math.ceil(recipe.time / 60) .. " min") or "-"
      local buttons, note = production.actions(s, recipe, q, tier, row.tier, stock)
      recipe_buttons[#rows + 1] = buttons
      rows[#rows + 1] = { recipe.name, recipe.rank or "-", base, recipe.materials or "-", note }
    end
    if #rows > 0 then
      pagelib.add_table(lines, width, {
        { title = "Recipe", w = "*" }, { title = "Rank", w = 5 }, { title = "Base time", w = 10 },
        { title = "Ingredients", w = 22 }, { title = "Action / Status", w = 27 },
      }, rows, actions, recipe_buttons)
    end
    add("")
  end

  for _, realm in ipairs(REALMS) do
    local names, buildings = realms[realm].names, realms[realm].buildings
    if #names > 0 then
      local label = pagelib.title(realm)
      add(pagelib.header(width, label, pagelib.REALM_COLOR[label]))
      for _, name in ipairs(names) do
        shown[name] = true
        draw_building(name, buildings[name])
      end
    end
  end

  local other = {}
  for name in pairs(queues) do
    if not shown[name] then other[#other + 1] = name end
  end
  table.sort(other)
  for _, name in ipairs(other) do draw_building(name, { recipes = {} }) end
  if not next(shown) and #other == 0 then
    add(pagelib.trunc(C.dim .. "No production jobs or available recipes." .. pagelib.RESET, width))
  end

  return lines, actions
end

return M
