local pagelib = require("pagelib")
local recipe_inputs = require("recipe_inputs")

local C = pagelib.C
local M = {}

function M.is_recipe(recipe)
  local id = recipe.id or ""
  return id:match("^prod%-") or id:match("^starter%-")
end

-- Idle stations have neither a running item nor pending manual work.
function M.empty_stations(s)
  if not s.jobs_received then return {} end
  local producers, busy, repeats = {}, {}, {}
  for name, kind in pairs(s.building_types or {}) do
    if kind == "producer" then producers[name] = true end
  end
  for _, entries in pairs(s.recipes_catalogue) do
    for _, recipe in ipairs(entries) do
      if recipe.building and recipe.production == 1 then producers[recipe.building] = true end
    end
  end
  for _, entries in pairs(s.recipes_known) do
    for _, recipe in ipairs(entries) do
      if recipe.building and M.is_recipe(recipe) then producers[recipe.building] = true end
    end
  end
  for _, queue in ipairs(s.queues) do
    if queue.building then
      producers[queue.building] = true
      busy[queue.building] = (queue.depth or 0) > 0 or (queue.current_id or "") ~= ""
        or (queue.current_due or 0) > 0 or (queue.current_name or "") ~= ""
    end
  end
  for _, rule in ipairs(s.repeat_rules) do
    producers[rule.building] = true
    repeats[rule.building] = rule.status or "Repeat recipe saved"
  end
  local rows = {}
  for _, building in ipairs(s.buildings) do
    local name = building.name
    if (building.tier or 0) > 0 and producers[name] and not busy[name] then
      rows[#rows + 1] = { name, repeats[name] or "No repeat recipe" }
    end
  end
  table.sort(rows, function(a, b) return a[1] < b[1] end)
  return rows
end

local function free_slots(s, queue)
  local room = s.queue_cap > 0 and s.queue_cap - s.queue_total or 1
  local cap = queue and (queue.cap or 0) > 0 and queue.cap or 5
  return math.min(room, cap - (queue and queue.depth or 0))
end

local function batch_items(command, recipe, first, room)
  local items = {}
  local inputs = recipe_inputs.parse(recipe.materials)
  for quantity = first, room do
    local cost = recipe_inputs.total(inputs, quantity)
    local time = (recipe.time or 0) > 0 and math.ceil(recipe.time * quantity / 60) .. " min base"
    local detail = (cost or "Cost unavailable") .. " | " .. (time or "Time unavailable")
    items[#items + 1] = { label = "Queue " .. quantity .. " | " .. detail,
      value = command .. " " .. quantity }
  end
  return items
end

local function recipe_menu(recipe, room, items)
  return { title = recipe.name .. " | " .. math.max(0, room) .. " free slots", items = items }
end

local function batch_menu(command, recipe, room)
  local items = batch_items(command, recipe, 2, room)
  return recipe_menu(recipe, room, items)
end

local function repeat_options(items, s, recipe, building, command)
  if not s.automation then return end
  local rule
  for _, candidate in ipairs(s.repeat_rules) do
    if candidate.building == recipe.building then
      rule = candidate
      break
    end
  end

  local configured = rule and rule.recipe == recipe.name
  local enabled = s.automation.enabled == 1
  if configured then
    local label = "Stop repeating this recipe"
    if rule.status then label = label .. " | " .. rule.status end
    items[#items + 1] = { label = label,
      value = "cmake auto clear " .. building }
  else
    local label = rule and ("Replace repeat for " .. rule.recipe) or "Repeat this recipe"
    items[#items + 1] = { label = enabled and label or (label .. " (save while paused)"),
      value = command }
  end
  items[#items + 1] = {
    label = enabled and "Pause all automation" or "Start all saved automation",
    value = enabled and "cmake auto off" or "cmake auto on",
  }
  items[#items + 1] = { label = "Open Automation", value = { page = "automation" } }
end

function M.eligibility(recipe, tier, required, skill)
  if not tier or tier < 1 then return "Build station", C.bright_red end
  if not required then return "Waiting for catalogue", C.yellow end
  if tier < required then return "Needs T" .. required, C.bright_red end
  if skill and skill.unlocked == 0 then return "Skill locked", C.bright_red end
  if (recipe.rank or 0) > 0 then
    if not skill then return "Waiting for skill", C.yellow end
    if (skill.rank or 0) < recipe.rank then return "Needs R" .. recipe.rank, C.bright_red end
  end
end

-- What storage lacks for one craft of `inputs`, sorted: "1x Bone Lattice",
-- and for an "A or B" input no option can cover, "2x Spirit Thread or
-- Aether Pearl". Single-option inputs claim their stock first; each "or"
-- input then takes the first option with enough left over.
function M.missing_inputs(inputs, stock)
  if recipe_inputs.has_stock(inputs, stock) then return {} end
  local missing, needed, names = {}, {}, {}
  for _, input in ipairs(inputs) do
    local options = input.names or { input.name }
    if #options == 1 then
      local key = options[1]:lower()
      needed[key], names[key] = (needed[key] or 0) + input.qty, options[1]
    end
  end
  for key, qty in pairs(needed) do
    local short = qty - (stock[key] or 0)
    if short > 0 then missing[#missing + 1] = short .. "x " .. names[key] end
  end
  for _, input in ipairs(inputs) do
    local options = input.names or { input.name }
    if #options > 1 then
      local covered = false
      for _, name in ipairs(options) do
        local key = name:lower()
        if (needed[key] or 0) + input.qty <= (stock[key] or 0) then
          needed[key], covered = (needed[key] or 0) + input.qty, true
          break
        end
      end
      if not covered then missing[#missing + 1] = input.qty .. "x " .. table.concat(options, " or ") end
    end
  end
  table.sort(missing)
  return missing
end

function M.recipe_hover(recipe, stock, blocked)
  local details = {}
  if recipe.materials and recipe.materials ~= "" then
    details[#details + 1] = "Per craft: " .. recipe.materials .. "."
    local inputs = recipe_inputs.parse(recipe.materials)
    if inputs and stock then
      local missing = M.missing_inputs(inputs, stock)
      if #missing > 0 then details[#details + 1] = "Missing from storage: " .. table.concat(missing, ", ") end
    end
  end
  if blocked and blocked ~= "" then details[#details + 1] = blocked .. "." end
  if #details > 0 then return table.concat(details, "\n") end
end

function M.actions(s, recipe, queue, tier, required, stock)
  if not M.is_recipe(recipe) then return { hover = M.recipe_hover(recipe, stock) }, "" end
  local note, color = M.eligibility(recipe, tier, required, s.skills[recipe.skill])
  local buttons = { hover = M.recipe_hover(recipe, stock, note) }
  if note then return buttons, color .. note .. pagelib.RESET end

  local building = pagelib.command_arg(recipe.building)
  local name = pagelib.command_arg(recipe.name)
  if not building or not name then return nil, "" end
  local args = building .. " " .. name
  local command = "cmake " .. args
  local room = free_slots(s, queue)
  local single = room > 0 and (command .. " 1") or nil
  local auto = "cmake auto repeat " .. args
  if room > 0 then
    buttons[#buttons + 1] = { label = "Queue 1", color = pagelib.C.bright_green,
      command = single, allow_repeat = true,
      hover = "Adds one item to the queue. The station spends the ingredients when work starts." }
  end
  if room > 1 then
    buttons[#buttons + 1] = { label = "More",
      hover = "Choose how many to queue and preview the total ingredients and base time.",
      menu = function() return batch_menu(command, recipe, room) end }
  end
  if s.automation then
    buttons[#buttons + 1] = { label = "Repeat", color = pagelib.C.yellow,
      hover = "Set this station's background recipe. Manual jobs go first and the material reserve applies.",
      menu = function()
      local items = {}
      repeat_options(items, s, recipe, building, auto)
      return { title = recipe.name, items = items }
    end }
  end
  if single or s.automation then
    buttons.primary = {
      key = args, command = single, allow_repeat = true,
      menu = function()
        local items = batch_items(command, recipe, 1, room)
        repeat_options(items, s, recipe, building, auto)
        return recipe_menu(recipe, room, items)
      end,
    }
  end
  return buttons, room <= 0 and (C.yellow .. "Queue full" .. pagelib.RESET) or ""
end

return M
