package.path = "3scapes/crafting/?.lua;" .. package.path

local recipe_inputs = require("recipe_inputs")

-- A plain row parses as before.
local plain = recipe_inputs.parse("2x Mana Crystal, 1x Sunleaf")
assert(#plain == 2 and plain[1].qty == 2 and plain[1].name == "Mana Crystal")
assert(plain[2].qty == 1 and plain[2].name == "Sunleaf")

-- A jewellery row takes either of two materials.
local either = recipe_inputs.parse("2x Spirit Thread or Aether Pearl")
assert(#either == 1 and either[1].qty == 2)
assert(either[1].name == "Spirit Thread")
assert(#either[1].names == 2 and either[1].names[2] == "Aether Pearl")

-- Craftable when either option alone has the quantity, never by mixing.
assert(recipe_inputs.has_stock(either, { ["aether pearl"] = 2 }))
assert(recipe_inputs.has_stock(either, { ["spirit thread"] = 3 }))
assert(not recipe_inputs.has_stock(either, { ["spirit thread"] = 1, ["aether pearl"] = 1 }))
assert(not recipe_inputs.has_stock(either, {}))

-- Totals keep both names.
assert(recipe_inputs.total(either, 3) == "6x Spirit Thread or Aether Pearl")
assert(recipe_inputs.total(plain, 2) == "4x Mana Crystal, 2x Sunleaf")

-- Three options stay ordered and still cannot be mixed within an entry.
local three = recipe_inputs.parse("2x A or B or C")
assert(#three == 1 and three[1].qty == 2 and three[1].name == "A")
assert(#three[1].names == 3)
assert(three[1].names[1] == "A" and three[1].names[2] == "B" and three[1].names[3] == "C")
assert(recipe_inputs.has_stock(three, { c = 2 }))
assert(not recipe_inputs.has_stock(three, { a = 1, b = 1, c = 1 }))
assert(recipe_inputs.total(three, 1) == "2x A or B or C")

-- Plain inputs use lowercase stock keys and accumulate repeated materials.
assert(recipe_inputs.has_stock(plain, { ["mana crystal"] = 2, sunleaf = 1 }))
assert(not recipe_inputs.has_stock(plain, { ["mana crystal"] = 1, sunleaf = 1 }))
local repeated = recipe_inputs.parse("2x Mana Crystal, 1x MANA CRYSTAL")
assert(recipe_inputs.has_stock(repeated, { ["mana crystal"] = 3 }))
assert(not recipe_inputs.has_stock(repeated, { ["mana crystal"] = 2 }))
local legacy = { { qty = 2, name = "Mana Crystal" } }
assert(recipe_inputs.has_stock(legacy, { ["mana crystal"] = 2 }))
assert(not recipe_inputs.has_stock(legacy, { ["mana crystal"] = 1 }))

-- Earlier choices are reconsidered when a later entry needs their stock.
local constrained = recipe_inputs.parse("1x A or B, 1x A")
assert(recipe_inputs.has_stock(constrained, { a = 1, b = 1 }))
assert(not recipe_inputs.has_stock(constrained, { a = 1 }))
local alternatives = recipe_inputs.parse("1x A or B, 1x A or B")
assert(recipe_inputs.has_stock(alternatives, { a = 1, b = 1 }))
assert(recipe_inputs.has_stock(alternatives, { a = 2 }))

-- Trim each option, including plain names.
local spaced = recipe_inputs.parse("2x Spirit Thread  or   Aether Pearl ")
assert(spaced[1].name == "Spirit Thread" and #spaced[1].names == 2)
assert(spaced[1].names[1] == "Spirit Thread" and spaced[1].names[2] == "Aether Pearl")
local spaced_plain = recipe_inputs.parse("1x  Sunleaf  ")
assert(spaced_plain[1].name == "Sunleaf" and spaced_plain[1].names[1] == "Sunleaf")

-- Malformed rows and absent inputs are rejected consistently.
assert(recipe_inputs.parse(nil) == nil)
assert(recipe_inputs.parse(123) == nil)
assert(recipe_inputs.parse({}) == nil)
for _, malformed in ipairs({ "", "Mana Crystal", "2 Mana Crystal", "2x", "2x A or ",
  "2x  or B", "2x or B", "2x   ", "2x A or   or B" }) do
  assert(recipe_inputs.parse(malformed) == nil, malformed)
end
assert(not recipe_inputs.has_stock(nil, {}))
assert(recipe_inputs.total(nil, 1) == nil)

print("crafting_recipe_inputs_test: ok")
