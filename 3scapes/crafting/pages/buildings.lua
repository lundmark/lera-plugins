-- Buildings page: every built building -> tier, plus refinery splits
-- (Craft.Buildings). Both fields are arrays of flat records, not mappings
-- keyed by building name -- that shape was confirmed to vanish entirely
-- over GMCP delivery (see crafting_daemon's gmcp.h _cgmcp_push_buildings).
local pagelib = require("pagelib")
local state = require("state")

local C = pagelib.C
local M = {}
local REALMS = { "Chaos", "Fantasy", "Science", "Global", "Other" }
local LEGACY_MAX_TIER = 5

local function type_heading(rows, kind, previous)
  local label = pagelib.building_type_label(kind, true) or "Other"
  if previous ~= label then
    rows[#rows + 1] = { C.yellow .. label .. pagelib.RESET }
  end
  return label
end

local function duration_text(seconds)
  local minutes = math.ceil(seconds / 60)
  if minutes < 60 then return minutes .. "m" end
  return string.format("%dh %02dm", math.floor(minutes / 60), minutes % 60)
end

local TIER_EFFECTS = {
  extractor = "Extracts raw materials. Higher tiers run faster when the gathering skill qualifies.",
  transmuter = "Converts refined materials into essence. Tiers 1–3 unlock one essence grade each.",
  enchanting = "Applies enchantments. Higher station tiers qualify for higher-tier recipes.",
  masterwork = "Upgrades crafted items into masterworks. The station tier must meet the recipe's requirements.",
  producer = "Makes finished items. Higher tiers unlock recipes and raise the speed and quality ceilings.",
}

local function building_hover(s, name, plan, current, target)
  local help = s.building_help[name] or {}
  local body = s.building_reference[name:lower():gsub(" ", "_")] or help.description
  local lines = { name }
  if body and body ~= "" then lines[1] = body end
  local tier = target or (current or 0) + 1
  if name == "Logistics Depot" then
    lines[#lines + 1] = "Each tier adds 150 base storage slots per material."
  elseif name == "Soul Well" then
    lines[#lines + 1] = "Each tier adds 50 soul capacity and unlocks the matching soul grade."
  elseif help.kind == "refinery" then
    local unlocked = {}
    for _, row in ipairs(s.refineries) do
      if row.building == name and row.tier > 2 * (tier - 1) and row.tier <= 2 * tier then
        unlocked[#unlocked + 1] = row.material .. (row.min_rank and (" (R" .. row.min_rank .. ")") or "")
      end
    end
    lines[#lines + 1] = tier <= 5 and ("Tier " .. tier .. " opens stages " .. (tier * 2 - 1)
      .. "–" .. (tier * 2) .. (#unlocked > 0 and (" | " .. table.concat(unlocked, ", ")) or ""))
      or "Refines raw materials through stages 1–10."
  elseif TIER_EFFECTS[help.kind] then
    lines[#lines + 1] = TIER_EFFECTS[help.kind]
  end
  local quote = s.upgrade_tiers[tier]
  if tier == 1 and plan then
    lines[#lines + 1] = "Tier 1 | " .. pagelib.fmt_num(plan.cost) .. " " .. plan.token
      .. " | " .. duration_text(plan.duration)
  elseif quote and plan then
    lines[#lines + 1] = "Tier " .. tier .. " | " .. pagelib.fmt_num(quote.cost)
      .. " T" .. tier .. " tokens " .. (plan.realm == "Global" and "per realm" or "in " .. plan.realm)
      .. " | " .. duration_text(quote.duration)
  end
  return table.concat(lines, "\n")
end

local function tier_color(t)
  if t >= 5 then return C.bright_green end
  if t >= 3 then return C.green end
  if t >= 1 then return C.yellow end
  return C.dim
end

local function plan_blocker(plan, entries, skills)
  local prerequisite = entries[plan.prerequisite]
  if plan.prerequisite ~= "" and (not prerequisite or (prerequisite.tier or 0) < 1) then
    return "Build " .. plan.prerequisite .. " first"
  end
  local skill = skills[plan.skill]
  if skill and skill.unlocked == 0 then
    return "Unlock " .. pagelib.title(plan.skill)
  end
end

local function build_menu(name, cost, duration, blocker)
  local arg = pagelib.command_arg(name)
  if not arg then return nil end
  local items = { { label = "View cost and requirements", value = "cbuild construct " .. arg } }
  if not blocker then
    items[#items + 1] = { label = "Queue Tier 1 construction", value = "cbuild construct " .. arg .. " confirm" }
  end
  return { title = name .. " | " .. cost .. " | " .. duration, items = items }
end

local function upgrade_action(name, building, plans, tiers)
  if not building.tier or building.tier < 1 or building.build or building.pending then return end
  local arg = pagelib.command_arg(name)
  local next_tier = building.tier + 1
  local quote = tiers[next_tier]
  if not arg or (not quote and building.tier >= LEGACY_MAX_TIER) then return end

  local plan = plans[name]
  local title = name .. " | Tier " .. next_tier
  local menu = { title = title, items = {
    { label = "View cost and token breakdown", value = "cbuild build " .. arg },
  } }
  if quote and plan then
    local realm = plan.realm == "Global" and "per realm" or "(" .. plan.realm .. ")"
    local cost = pagelib.fmt_num(quote.cost) .. " T" .. next_tier .. " tokens " .. realm
    menu.title = title .. " | " .. cost .. " | " .. duration_text(quote.duration)
    menu.items[#menu.items + 1] = {
      label = "Queue Tier " .. next_tier .. " upgrade",
      value = "cbuild upgrade-to " .. next_tier .. " " .. arg .. " confirm",
    }
  end
  return {
    { label = "Upgrade", menu = menu },
    primary = { key = name, menu = menu, left_menu = true },
  }
end

local function add_unbuilt(lines, actions, width, s, entries)
  local groups = { Chaos = {}, Fantasy = {}, Science = {}, Global = {}, Other = {} }
  for _, plan in ipairs(s.build_plans) do
    local group = groups[plan.realm] or groups.Other
    if not entries[plan.name] then group[#group + 1] = plan end
  end
  local heading = false
  for _, realm in ipairs(REALMS) do
    local plans = groups[realm]
    if plans and #plans > 0 then
      if not heading then
        lines[#lines + 1] = ""
        lines[#lines + 1] = pagelib.header(width, "Unbuilt Buildings")
        heading = true
      end
      table.sort(plans, function(a, b)
        return pagelib.building_type_less(s.building_types, a.name, b.name)
      end)
      lines[#lines + 1] = pagelib.header(width, realm, pagelib.REALM_COLOR[realm])
      local rows, buttons = {}, {}
      local last_type
      for _, plan in ipairs(plans) do
        local kind = s.building_types[plan.name]
        if next(s.building_types) then last_type = type_heading(rows, kind, last_type) end
        local blocker = plan_blocker(plan, entries, s.skills)
        local cost = pagelib.fmt_num(plan.cost) .. " " .. plan.token
        local duration = duration_text(plan.duration)
        local menu = build_menu(plan.name, cost, duration, blocker)
        local label = menu and C.bright_cyan .. plan.name .. pagelib.RESET or plan.name
        local status = blocker and (C.bright_red .. blocker) or (C.bright_green .. "Available")
        rows[#rows + 1] = { label, cost, duration, status .. pagelib.RESET, "" }
        if menu then
          buttons[#rows] = {
            { label = blocker and "Details" or "Build", menu = menu,
              hover = blocker or "Review the token cost and requirements before confirming construction." },
            primary = { key = plan.name, menu = menu, left_menu = true },
          }
        end
        buttons[#rows] = buttons[#rows] or {}
        buttons[#rows].hover = building_hover(s, plan.name, plan)
      end
      pagelib.add_table(lines, width, {
        { title = "Building", w = "*" }, { title = "T1 cost", w = 16 }, { title = "Build time", w = 10 },
        { title = "Requirements", w = 28 }, { title = "Action", w = 11 },
      }, rows, actions, buttons)
      lines[#lines + 1] = ""
    end
  end
end

function M.lines(width)
  width = pagelib.page_width(width)
  local s = state.get()
  local lines, actions = {}, {}
  local function add(text) lines[#lines + 1] = text end

  if #s.buildings == 0 and #s.builds == 0 and #s.pending_builds == 0 and #s.build_plans == 0 then
    add(pagelib.trunc(C.dim .. "No buildings constructed yet." .. pagelib.RESET, width))
    return lines
  end

  local entries, names = {}, {}
  local function entry(name)
    if not entries[name] then
      entries[name] = {}
      names[#names + 1] = name
    end
    return entries[name]
  end
  for _, b in ipairs(s.buildings) do entry(b.name or "?").tier = b.tier end
  for _, b in ipairs(s.pending_builds) do entry(b.building or "?").pending = b.tier end
  for _, b in ipairs(s.builds) do entry(b.building or "?").build = b end
  table.sort(names, function(a, b) return pagelib.building_type_less(s.building_types, a, b) end)

  local plans, groups, buttons, last_types = {}, {}, {}, {}
  for _, realm in ipairs(REALMS) do groups[realm], buttons[realm] = {}, {} end
  for _, plan in ipairs(s.build_plans) do plans[plan.name] = plan end
  for _, name in ipairs(names) do
    local plan = plans[name]
    local realm = (plan and groups[plan.realm]) and plan.realm or "Other"
    local rows = groups[realm]
    local kind = s.building_types[name]
    if next(s.building_types) then
      last_types[realm] = type_heading(rows, kind, last_types[realm])
    end
    local b = entries[name]
    local current = b.tier and (tier_color(b.tier) .. "T" .. b.tier .. pagelib.RESET) or "-"
    local target = b.build and b.build.tier or b.pending
    local status = b.build and (C.bright_cyan .. "Under construction")
      or b.pending and (C.yellow .. "Awaiting funding") or (C.bright_green .. "Built")
    local timer = b.build and pagelib.job_time(b.build.due, b.build.duration, s.jobs_clock) or "-"
    local button = upgrade_action(name, b, plans, s.upgrade_tiers)
    local label = button and C.bright_cyan .. name .. pagelib.RESET or name
    rows[#rows + 1] = { label, current, target and ("T" .. target) or "-", status .. pagelib.RESET, timer, "" }
    local cell = button or {}
    cell.hover = building_hover(s, name, plans[name], b.tier, target)
    buttons[realm][#rows] = cell
  end
  if #names > 0 then
    add(pagelib.header(width, "Buildings"))
    for _, realm in ipairs(REALMS) do
      local rows = groups[realm]
      if #rows > 0 then
        add(pagelib.header(width, realm, pagelib.REALM_COLOR[realm]))
        pagelib.add_table(lines, width, {
          { title = "Building", w = "*" }, { title = "Tier", w = 6 }, { title = "Target", w = 7 },
          { title = "Status", w = 20 }, { title = "Completion", w = 29 }, { title = "Action", w = 11 },
        }, rows, actions, buttons[realm])
      end
    end
  end
  add_unbuilt(lines, actions, width, s, entries)

  -- Refineries have their own tab now. This used to inline every allocation
  -- here, which was reasonable while the server sent only the stages that had
  -- one; it now sends the whole ten-stage chain per refinery, so reproducing
  -- it here would bury the building list under sixty mostly-empty rows.
  -- A one-line summary keeps the cross-reference without the noise.
  if #s.refineries > 0 then
    local seen, count, allocated = {}, 0, 0
    for _, r in ipairs(s.refineries) do
      local k = r.building or "?"
      if not seen[k] then seen[k] = true; count = count + 1 end
      if (r.percent or 0) > 0 then allocated = allocated + 1 end
    end
    add("")
    add(pagelib.trunc(string.format(
      "%s%d refiner%s, %d allocated stage%s -- see the Refinery tab%s",
      C.dim, count, count == 1 and "y" or "ies",
      allocated, allocated == 1 and "" or "s", pagelib.RESET), width))
  end

  return lines, actions
end

return M
