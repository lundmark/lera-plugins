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

print("crafting_recipe_inputs_test: ok")
