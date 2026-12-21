-- Inventory page: live tokens, souls, and material stock (Craft.State) --
-- the cinv/csouls equivalent. State's mapping-keyed-by-dynamic-name fields
-- (material name, realm name, tier number) don't survive GMCP delivery
-- intact, so the server sends arrays of flat records instead -- every field
-- here reads from those arrays, not from a lookup-by-name mapping.
local pagelib = require("pagelib")
local recipe_inputs = require("recipe_inputs")
local state = require("state")

local C = pagelib.C
local M = {}

local REALMS = { "Chaos", "Fantasy", "Science" }
local TYPE_COLOR = { raw = C.white, refined = C.bright_green, special = C.magenta }
local QUALITY_COLOR = {
  crude = C.yellow, poor = C.dim, average = C.white,
  good = C.bright_green, superior = C.bright_cyan, legendary = C.magenta,
}

local function color_label(text, colors)
  local color = colors[text:lower()]
  return color and (color .. text .. pagelib.RESET) or text
end

local function quality_spread(text)
  if not text or text == "" then return "-" end
  return (text:gsub("%a+", function(word) return color_label(word, QUALITY_COLOR) end))
end

local function material_sources(s)
  local sources, uses = {}, {}
  for _, r in ipairs(s.refineries) do
    if r.material and r.building then
      sources[r.material:lower()] = r.building .. " stage " .. r.tier
    end
  end
  for _, recipes in pairs(s.recipes_known) do
    for _, recipe in ipairs(recipes) do
      if recipe.name then
        for _, input in ipairs(recipe_inputs.parse(recipe.materials) or {}) do
          for _, name in ipairs(input.names or { input.name }) do
            local key = name:lower()
            uses[key] = uses[key] or {}
            uses[key][recipe.name] = true
          end
        end
      end
    end
  end
  return sources, uses
end

local function material_hover(material, sources, uses)
  local name = (material.name or ""):lower()
  local lines = {}
  if sources[name] then lines[#lines + 1] = "Produced at " .. sources[name] .. "." end
  if uses[name] then
    local recipes = {}
    for recipe in pairs(uses[name]) do recipes[#recipes + 1] = recipe end
    table.sort(recipes)
    local count = #recipes
    local extra = count > 3 and (" and " .. (count - 3) .. " more") or ""
    lines[#lines + 1] = "Used by: " .. table.concat(recipes, ", ", 1, math.min(3, count)) .. extra .. "."
  end
  if #lines > 0 then return table.concat(lines, "\n") end
end

local GRADES = {
  { "crude", QUALITY_COLOR.crude }, { "poor", QUALITY_COLOR.poor },
  { "average", QUALITY_COLOR.average }, { "good", QUALITY_COLOR.good },
  { "superior", QUALITY_COLOR.superior }, { "legendary", QUALITY_COLOR.legendary },
}

local MATERIAL_COLUMNS = {
  { title = "Material", w = "*" }, { title = "In stock", w = 9 }, { title = "Type", w = 12 },
}
local GRADE_INDENT = "  "

local function add_grade_rows(rows, material, width)
  if type(material.grades) ~= "string" or material.grades == "" then
    -- Older servers send only the quality text ("2 good, superior").
    if material.quality and material.quality ~= "" then
      rows[#rows + 1] = { GRADE_INDENT .. quality_spread(material.quality), "", "", continuation = true }
    end
    return
  end
  local detail, index = "", 0
  for part in material.grades:gmatch("[^,]+") do
    index = index + 1
    local count, grade = tonumber(part), GRADES[index]
    if count and count > 0 and grade then
      local entry = pagelib.fmt_num(count) .. "x " .. grade[2] .. grade[1] .. pagelib.RESET
      if detail ~= "" and pagelib.visible_width(detail .. ", " .. entry) > width then
        rows[#rows + 1] = { GRADE_INDENT .. detail, "", "", continuation = true }
        detail = ""
      end
      detail = detail == "" and entry or (detail .. ", " .. entry)
    end
  end
  if detail ~= "" then rows[#rows + 1] = { GRADE_INDENT .. detail, "", "", continuation = true } end
end

function M.lines(width)
  width = pagelib.page_width(width)
  local s = state.get()
  local lines, actions = {}, {}
  local function add(text) lines[#lines + 1] = text end

  if #s.ready > 0 then
    pagelib.action_row(lines, actions, width, {
      { label = "Collect all", command = "ccollect",
        hover = "Moves finished items from the outbox into your inventory if you can carry them." },
    }, #s.ready .. " finished")
  end

  add(pagelib.header(width, "Storage and Souls"))
  local capacity = {
    { "Material storage", pagelib.meter(s.stock_used, s.stock_cap, 32) },
    { "All souls", pagelib.meter(s.souls, s.soul_cap, 32) },
  }
  -- Same tier names + T#/cap rows as csouls, not a bare "T1 50" tally.
  local any_tier = false
  for _, t in ipairs(s.soul_tiers) do
    if (t.cap or 0) > 0 or (t.count or 0) > 0 then any_tier = true end
  end
  if any_tier then
    local sorted_tiers = {}
    for _, t in ipairs(s.soul_tiers) do sorted_tiers[#sorted_tiers + 1] = t end
    table.sort(sorted_tiers, function(a, b) return (a.tier or 0) < (b.tier or 0) end)
    for _, t in ipairs(sorted_tiers) do
      if (t.cap or 0) > 0 or (t.count or 0) > 0 then
        capacity[#capacity + 1] = { "T" .. tostring(t.tier) .. " " .. (t.name or "?"),
          pagelib.meter(t.count, t.cap, 32) }
      end
    end
  end
  pagelib.add_table(lines, width, {
    { title = "Resource", w = "*" }, { title = "Used / Capacity", w = 32 },
  }, capacity)

  add("")
  add(pagelib.header(width, "Currency Tokens"))
  -- The server now always sends all 15 (3 realms x 5 tiers), zero or not, so
  -- every tier is listed here even at 0 -- no more guessing whether an
  -- absent realm means "you have none" or "dropped somewhere".
  do
    for _, realm in ipairs(REALMS) do
      local rc = pagelib.REALM_COLOR[realm] or C.white
      local rows_in = {}
      for _, t in ipairs(s.tokens) do
        if t.realm == realm then rows_in[#rows_in + 1] = t end
      end
      table.sort(rows_in, function(a, b) return (a.level or 0) < (b.level or 0) end)
      local rows = {}
      for _, t in ipairs(rows_in) do
        rows[#rows + 1] = { (t.name or ("T" .. tostring(t.level))) .. " token",
          pagelib.fmt_num(t.qty or 0) }
      end
      if #rows > 0 then
        add(pagelib.header(width, realm, rc))
        pagelib.add_table(lines, width, {
          { title = "Token", w = "*" }, { title = "In stock", w = 12 },
        }, rows)
        add("")
      end
    end
  end

  add(pagelib.header(width, "Materials"))
  if #s.materials == 0 then
    add(pagelib.trunc(C.dim .. "  none in stock" .. pagelib.RESET, width))
  else
    local sources, uses = material_sources(s)
    -- Grouped "Chaos Realm" / "Fantasy Realm" / "Science Realm", same as
    -- cinv -- plus a trailing Cross-Realm bucket for the handful of
    -- materials (Prime Essence and the like) that aren't realm-bound.
    local groups, order = {}, {}
    for _, m in ipairs(s.materials) do
      local k = m.realm or "Cross-Realm"
      if not groups[k] then groups[k] = {}; order[#order + 1] = k end
      table.insert(groups[k], m)
    end
    local rank = { Chaos = 1, Fantasy = 2, Science = 3, ["Cross-Realm"] = 4 }
    table.sort(order, function(a, b) return (rank[a] or 9) < (rank[b] or 9) end)

    for _, realm in ipairs(order) do
      local rows_in = groups[realm]
      table.sort(rows_in, function(a, b) return (a.name or "") < (b.name or "") end)
      local rc = pagelib.REALM_COLOR[realm] or C.bright_cyan
      add(pagelib.header(width, realm, rc))
      local rows, details = {}, {}
      local grade_width = math.max(12,
        pagelib.flexible_width(width, MATERIAL_COLUMNS) - #GRADE_INDENT)
      for _, m in ipairs(rows_in) do
        rows[#rows + 1] = { pagelib.title(m.name or "?"), pagelib.fmt_num(m.qty),
          color_label(m.category or "", TYPE_COLOR) }
        details[#rows] = { hover = material_hover(m, sources, uses) }
        add_grade_rows(rows, m, grade_width)
      end
      pagelib.add_table(lines, width, MATERIAL_COLUMNS, rows, actions, details)
    end
  end

  if not state.has_data() then
    add("")
    add(pagelib.trunc(C.dim .. "No Craft.* data received yet this connection."
      .. pagelib.RESET, width))
  end

  return lines, actions
end

return M
