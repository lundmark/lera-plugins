-- Read-only previews use the same server checks as their spending commands.
local pagelib = require("pagelib")
local state = require("state")

local C = pagelib.C
local M = {}
local session, selection
local REALMS = { "chaos", "fantasy", "science" }
local RECIPE_BIT = { chaos = 1, fantasy = 2, science = 4 }

local function current()
  local s = state.get()
  if session ~= s then
    session = s
    selection = { realm = "chaos" }
  end
  return s, selection
end

local function refresh()
  local s, sel = current()
  s.gear_quote, sel.request = nil, nil
  sel.refreshed = lera.time()
  mud.send("cgear gmcp")
end

local function open()
  local s, sel = current()
  if not s.gear and (not sel.refreshed or lera.time() - sel.refreshed > 15) then
    refresh()
  end
end

local function item_id(value)
  return type(value) == "string" and value:match("^#%d+$") and value
end

local function enchant_id(value)
  return type(value) == "string" and value:match("^[a-z]+_[a-z]+$") and value
end

local function find_item(items, id)
  for _, item in ipairs(items) do
    if item.id == id then return item end
  end
end

local function preview(lines, actions, width, s, sel, request, confirm)
  local quote = s.gear_quote
  if quote and sel.request == request and quote.request == request then
    local command = confirm(quote)
    if command then
      if quote.result then lines[#lines + 1] = pagelib.trunc(quote.result, width) end
      if quote.cost then
        for cost in quote.cost:gmatch("[^,]+") do
          lines[#lines + 1] = pagelib.trunc("  " .. cost:gsub("^%s+", ""), width)
        end
      end
      pagelib.action_row(lines, actions, width, {
        { label = "Confirm", activate = function()
          if state.get() ~= s or s.gear_quote ~= quote or sel.request ~= request then return end
          s.gear_quote, sel.request = nil, nil
          mud.send(command)
          mud.send("cgear gmcp")
        end },
      })
    end
  end
  pagelib.action_row(lines, actions, width, {
    { label = "Preview", activate = function()
      s.gear_quote, sel.request = nil, request
      mud.send(request)
    end },
  }, "Requirements and costs checked by the game")
end

local function draw_items(lines, actions, width, items, selected, choose, enchant)
  local rows, buttons = {}, {}
  for _, item in ipairs(items) do
    local id = item_id(item.id)
    if id and (not enchant or item.kind == "weapon" or item.kind == "armour") then
      local status = enchant and (tostring(item.used) .. "/" .. tostring(item.slots))
        or ("MW " .. tostring(item.mw or 0))
      rows[#rows + 1] = { (item.name or "Item") .. " " .. id, status }
      buttons[#rows] = { { label = id == selected and "Selected" or "Select",
        activate = function() choose(id) end } }
    end
  end
  if #rows == 0 then
    lines[#lines + 1] = pagelib.trunc("No matching crafted gear carried.", width)
    return
  end
  pagelib.add_table(lines, width, {
    { title = "Carried item", w = "*" }, { title = enchant and "Slots used" or "Level", w = 10 },
    { title = "Action", w = 11 },
  }, rows, actions, buttons)
end

local function draw_queue(lines, actions, width, s)
  local rows = {}
  for _, job in ipairs(s.masterwork) do
    rows[#rows + 1] = { job.name, job.target, pagelib.job_time(job.due, job.duration, s.jobs_clock) }
  end
  if #rows > 0 then
    lines[#lines + 1] = pagelib.header(width, "Masterwork Queue")
    pagelib.add_table(lines, width, {
      { title = "Item", w = "*" }, { title = "Target", w = 8 }, { title = "Completion", w = 28 },
    }, rows)
  end
  local buttons = { { label = "Automation", page = "automation" } }
  if s.automation then
    local collect = s.automation.collect == 1
    buttons[#buttons + 1] = { label = collect and "Auto-collect on" or "Auto-collect off",
      command = collect and "cmake auto collect off" or "cmake auto collect on" }
  end
  if #s.ready > 0 or #rows > 0 then
    buttons[#buttons + 1] = { label = "Collect all", command = "ccollect" }
  end
  pagelib.action_row(lines, actions, width, buttons)
  if s.automation and s.automation.collect == 1 and s.automation.enabled ~= 1 then
    lines[#lines + 1] = pagelib.trunc("Auto-collect waits while automation is paused.", width)
  end
end

M.masterwork = { open = open }

function M.masterwork.lines(width)
  width = pagelib.page_width(width)
  local s, sel = current()
  local lines, actions = { pagelib.header(width, "Masterwork") }, {}
  pagelib.action_row(lines, actions, width, { { label = "Refresh gear", activate = refresh } })
  draw_queue(lines, actions, width, s)
  if not s.gear then
    lines[#lines + 1] = pagelib.trunc("Waiting for carried gear from the game.", width)
    return lines, actions
  end

  local items = s.gear.items or {}
  local item = find_item(items, sel.masterwork)
  local id = item and item_id(item.id)
  if id then
    local request = "cmaster item " .. id
    lines[#lines + 1] = pagelib.trunc((item.name or "Item") .. " " .. id, width)
    preview(lines, actions, width, s, sel, request, function(quote)
      if type(quote.step) == "number" and quote.step % 1 == 0
        and quote.step >= 1 and quote.step <= 4 then
        return request .. " " .. quote.step .. " confirm"
      end
    end)
  end
  draw_items(lines, actions, width, items, sel.masterwork, function(chosen)
    sel.masterwork, sel.request = chosen, nil
  end)
  return lines, actions
end

local function sorted_enchants(enchants)
  local sorted = {}
  for _, recipe in ipairs(enchants) do
    if enchant_id(recipe.id) then sorted[#sorted + 1] = recipe end
  end
  table.sort(sorted, function(a, b)
    local ar, br = tonumber(a.rank) or math.huge, tonumber(b.rank) or math.huge
    if ar ~= br then return ar < br end
    local at, bt = tonumber(a.tier) or math.huge, tonumber(b.tier) or math.huge
    if at ~= bt then return at < bt end
    return a.id < b.id
  end)
  return sorted
end

local function enchant_row(recipe, known, index)
  local color = index % 2 == 1 and C.bright_white or C.white
  local row = {
    pagelib.title(recipe.id:gsub("_", " ")), recipe.effect or "",
    "T" .. tostring(recipe.tier) .. " R" .. tostring(recipe.rank), recipe.cost or "",
  }
  for column, text in ipairs(row) do
    row[column] = color .. text .. pagelib.RESET
  end

  if recipe.known == nil then
    row[5] = ""
  elseif known then
    row[5] = C.bright_green .. "Known" .. pagelib.RESET
  elseif tonumber(recipe.rank) == 1 then
    row[5] = C.bright_cyan .. "Runa" .. pagelib.RESET
  else
    row[5] = C.yellow .. "Scroll needed" .. pagelib.RESET
  end
  return row
end

M.enchant = { open = function()
  local _, sel = current()
  if not sel.refreshed or lera.time() - sel.refreshed > 15 then refresh() end
end }

function M.enchant.lines(width)
  width = pagelib.page_width(width)
  local s, sel = current()
  local lines, actions = { pagelib.header(width, "Enchanting") }, {}
  pagelib.action_row(lines, actions, width, {
    { label = "Refresh gear", activate = refresh },
    { label = "Souls", command = "csouls" },
    { label = "Infuse", command = "infuse" },
    { label = sel.rune and "Enchant gear" or "Make rune", activate = function()
      sel.rune, sel.request = not sel.rune, nil
    end },
  })
  if not s.gear then
    lines[#lines + 1] = pagelib.trunc("Waiting for carried gear and enchant options from the game.", width)
    return lines, actions
  end

  local realms = {}
  for _, realm in ipairs(REALMS) do
    realms[#realms + 1] = {
      label = pagelib.title(realm) .. (realm == sel.realm and " *" or ""),
      activate = function() sel.realm, sel.request = realm, nil end,
    }
  end
  pagelib.action_row(lines, actions, width, realms)
  local items = s.gear.items or {}
  local item = find_item(items, sel.enchant)
  local id = item and item_id(item.id)
  local rows, buttons = {}, {}
  for _, recipe in ipairs(sorted_enchants(s.gear.enchants or {})) do
    local key = recipe.id
    if sel.rune or (id and recipe.kind == item.kind) then
      local known = recipe.known == nil
        or math.floor((tonumber(recipe.known) or 0) / RECIPE_BIT[sel.realm]) % 2 == 1
      if known and key == sel.recipe then
        local prefix = "cenchant " .. (sel.rune and "rune " or "") .. sel.realm .. " " .. key
        local target = sel.rune and "" or (" on " .. id)
        local request = "cenchant preview " .. prefix:sub(10) .. target
        lines[#lines + 1] = pagelib.trunc(pagelib.title(key:gsub("_", " "))
          .. (sel.rune and " rune" or (" on " .. (item.name or "Item") .. " " .. id)), width)
        preview(lines, actions, width, s, sel, request, function(quote)
          local used, step = quote.used, quote.step
          if type(used) == "number" and used % 1 == 0 and used >= 0 and used <= 3
            and type(step) == "number" and step % 1 == 0 and step >= 1 and step <= 6 then
            return prefix .. " expect " .. used .. " " .. step .. target
          end
        end)
      end
      rows[#rows + 1] = enchant_row(recipe, known, #rows + 1)
      if known then
        buttons[#rows] = { { label = key == sel.recipe and "Selected" or "Select",
          activate = function() sel.recipe, sel.request = key, nil end } }
      end
    end
  end
  if not sel.rune then
    draw_items(lines, actions, width, items, sel.enchant, function(chosen)
      sel.enchant, sel.recipe, sel.request = chosen, nil, nil
    end, true)
  end
  if #rows > 0 then
    pagelib.add_table(lines, width, {
      { title = "Enchantment", w = "*" }, { title = "Effect", w = 17 },
      { title = "Requires", w = 10 }, { title = "Base cost", w = 14 }, { title = "Recipe", w = 14 },
      { title = "Action", w = 10 },
    }, rows, actions, buttons)
  end
  return lines, actions
end

return M
