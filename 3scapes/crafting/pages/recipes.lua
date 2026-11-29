-- Known recipes and unlearned production recipes, in required rank order.
local pagelib = require("pagelib")
local production = require("production")
local recipe_inputs = require("recipe_inputs")
local state = require("state")

local C = pagelib.C
local M = {}
local REALMS = { "Chaos", "Fantasy", "Science" }
local query, craftable_only = "", false

function M.search(text)
  query = text:gsub("[%c]", ""):match("^%s*(.-)%s*$"):lower()
end

local function matches(recipe)
  return query == "" or (recipe.name or ""):lower():find(query, 1, true)
    or (recipe.materials or ""):lower():find(query, 1, true)
end

local function can_make(recipe, tiers, owned, skills, stock)
  local required = tiers[recipe.building] and tiers[recipe.building][recipe.name]
  return production.is_recipe(recipe)
    and not production.eligibility(recipe, owned[recipe.building], required, skills[recipe.skill])
    and recipe_inputs.has_stock(recipe_inputs.parse(recipe.materials), stock)
end

local function duration(seconds)
  if not seconds or seconds <= 0 then return "-" end
  local hours = math.floor(seconds / 3600)
  local minutes = math.floor(seconds % 3600 / 60)
  if hours > 0 then return string.format("%dh %dm", hours, minutes) end
  if minutes > 0 then return string.format("%dm %ds", minutes, seconds % 60) end
  return seconds .. "s"
end

local function render_list(lines, width, records, types, actions, recipe_actions)
  local spec = recipe_actions and {
    { title = "Recipe", w = "*" }, { title = "Rank", w = 5 },
    { title = "Station", w = 20 }, { title = "Base time", w = 9 },
    { title = "Ingredients", w = 18 }, { title = "Action / Status", w = 22 },
  } or {
    { title = "Recipe", w = "*" }, { title = "Rank", w = 5 },
    { title = "Station", w = 34 }, { title = "Tier", w = 5 },
  }
  table.sort(records, function(a, b) return pagelib.recipe_rank_less(a.recipe, b.recipe) end)
  local rows, buttons = {}, {}
  for _, entry in ipairs(records) do
    local recipe = entry.recipe
    local name = recipe.name or recipe.id or "?"
    local station = recipe.building or "?"
    if station == "" or station == "?" then station = "Other" end
    station = pagelib.REALM_COLOR[entry.realm] .. pagelib.building_label(station, types) .. pagelib.RESET
    local rank = recipe.rank or "-"
    if recipe_actions then
      local materials = recipe.materials and recipe.materials ~= "" and recipe.materials or "-"
      local row_buttons, status = recipe_actions(entry)
      if row_buttons and row_buttons.primary then
        name = C.bright_cyan .. name .. pagelib.RESET
      end
      rows[#rows + 1] = { name, rank, station, duration(recipe.time), materials, status }
      buttons[#rows] = row_buttons
    else
      rows[#rows + 1] = { name, rank, station, recipe.tier or "-" }
    end
  end
  pagelib.add_table(lines, width, spec, rows, actions, recipe_actions and buttons)
  lines[#lines + 1] = ""
end

function M.lines(width)
  width = pagelib.page_width(width)
  local s = state.get()
  local lines, actions = {}, {}
  if #s.ready > 0 then
    pagelib.action_row(lines, actions, width, {
      { label = "Collect all", command = "ccollect" },
    }, #s.ready .. " finished")
  end
  pagelib.action_row(lines, actions, width, {
    { label = "Production", page = "jobs" }, { label = "Inventory", page = "inventory" },
  })
  local filters = { {
    label = craftable_only and "All recipes" or "Can craft now",
    activate = function() craftable_only = not craftable_only end,
  } }
  if query ~= "" then
    filters[#filters + 1] = { label = "Clear search", activate = function() M.search("") end }
  end
  pagelib.action_row(lines, actions, width, filters)
  if query ~= "" then
    lines[#lines + 1] = pagelib.trunc("Search: " .. query, width)
  else
    lines[#lines + 1] = pagelib.trunc(C.dim .. "/craft recipes <name or ingredient>" .. pagelib.RESET, width)
  end
  if craftable_only then
    lines[#lines + 1] = pagelib.trunc("Known production recipes with a qualified station and enough stock for one.", width)
  end
  lines[#lines + 1] = pagelib.trunc(C.dim .. "Click a recipe to queue one. Right-click for more."
    .. pagelib.RESET, width)
  lines[#lines + 1] = ""

  local owned, queues = {}, {}
  for _, building in ipairs(s.buildings) do owned[building.name] = building.tier end
  for _, queue in ipairs(s.queues) do if queue.building then queues[queue.building] = queue end end
  local stock = recipe_inputs.stock(s.materials)
  local known, catalogue, tiers_by_realm = {}, {}, {}
  for _, realm in ipairs(REALMS) do
    local key = realm:lower()
    local learned_names, tiers = {}, {}
    tiers_by_realm[realm] = tiers
    for _, entry in ipairs(s.recipes_catalogue[key] or {}) do
      if entry.building and entry.name then
        tiers[entry.building] = tiers[entry.building] or {}
        tiers[entry.building][entry.name] = entry.tier
      end
    end
    for _, recipe in ipairs(s.recipes_known[key] or {}) do
      if recipe.building and recipe.name then
        learned_names[recipe.building] = learned_names[recipe.building] or {}
        learned_names[recipe.building][recipe.name] = true
      end
      if matches(recipe) and (not craftable_only or can_make(recipe, tiers, owned, s.skills, stock)) then
        known[#known + 1] = { recipe = recipe, realm = realm }
      end
    end
    if not craftable_only then
      for _, recipe in ipairs(s.recipes_catalogue[key] or {}) do
        local station = learned_names[recipe.building]
        if (not station or not station[recipe.name]) and matches(recipe) then
          catalogue[#catalogue + 1] = { recipe = recipe, realm = realm }
        end
      end
    end
  end

  if #known > 0 then
    lines[#lines + 1] = pagelib.header(width, "Known Recipes (" .. #known .. ")")
    render_list(lines, width, known, s.building_types, actions, function(entry)
      local recipe = entry.recipe
      local building = recipe.building
      local tiers = tiers_by_realm[entry.realm]
      local required = tiers[building] and tiers[building][recipe.name]
      return production.actions(s, recipe, queues[building], owned[building], required, stock)
    end)
  end
  if #catalogue > 0 then
    lines[#lines + 1] = pagelib.header(width, "Production Catalogue (Unlearned)")
    render_list(lines, width, catalogue, s.building_types)
  end
  if #known == 0 and #catalogue == 0 then
    lines[#lines + 1] = query ~= "" and "No matching recipes."
      or (craftable_only and "No production recipes can start with current stock." or "Waiting for recipes.")
  end
  return lines, actions
end

return M
