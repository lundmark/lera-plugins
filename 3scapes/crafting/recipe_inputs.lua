local M = {}

function M.stock(materials)
  local stock = {}
  for _, row in ipairs(materials) do
    if row.name then
      local key = row.name:lower()
      stock[key] = (stock[key] or 0) + (row.qty or 0)
    end
  end
  return stock
end

-- Craft.Recipes sends flat strings such as "2x Mana Crystal, 1x Sunleaf".
-- A jewellery row takes either of two materials: "2x Spirit Thread or
-- Aether Pearl"; its entry keeps both in `names` (`name` is the first).
function M.parse(text)
  if type(text) ~= "string" or text == "" then return nil end
  local inputs = {}
  for entry in (text .. ","):gmatch("([^,]*),") do
    local qty, name = entry:match("^%s*(%d+)x(%s.*)$")
    if not qty then return nil end
    local names = {}
    for option in (name .. " or "):gmatch("(.-) or ") do
      option = option:match("^%s*(.-)%s*$")
      if option == "" then return nil end
      names[#names + 1] = option
    end
    inputs[#inputs + 1] = { qty = tonumber(qty), name = names[1], names = names }
  end
  return inputs
end

function M.has_stock(inputs, stock)
  if not inputs then return false end
  local needed = {}
  local function search(index)
    local input = inputs[index]
    if not input then return true end
    -- One option must supply the full quantity; retry if later entries fail.
    for _, name in ipairs(input.names or { input.name }) do
      local key = name:lower()
      local previous = needed[key] or 0
      if previous + input.qty <= (stock[key] or 0) then
        needed[key] = previous + input.qty
        if search(index + 1) then return true end
        needed[key] = previous
      end
    end
    return false
  end
  return search(1)
end

function M.total(inputs, quantity)
  if not inputs then return nil end
  local labels = {}
  for _, input in ipairs(inputs) do
    labels[#labels + 1] = input.qty * quantity .. "x "
      .. table.concat(input.names or { input.name }, " or ")
  end
  return table.concat(labels, ", ")
end

return M
