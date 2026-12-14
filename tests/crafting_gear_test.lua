package.path = "3scapes/crafting/?.lua;" .. package.path
local now = 1000
lera = { time = function() return now end }
local sent = {}
mud = { send = function(command) sent[#sent + 1] = command end }

local protocol = require("protocol")
local state = require("state")
local gear = require("pages.gear")
local inventory = require("pages.inventory")
local pagelib = require("pagelib")
protocol.on_apply(state.apply)

local function action(page, label, occurrence)
  local _, actions = page.lines(106)
  for row = 1, 200 do
    for _, button in ipairs(actions[row] or {}) do
      -- The rendered button text names the action, including in table cells.
      local lines = page.lines(106)
      local text = lines[row]:gsub("\27%[[%d;]*m", "")
      if text:sub(button.first + 1, button.last) == "[" .. label .. "]" then
        occurrence = (occurrence or 1) - 1
        if occurrence == 0 then return button.activate end
      end
    end
  end
end

gear.masterwork.open()
assert(sent[1] == "cgear gmcp")
protocol.on_gmcp("Craft.Gear", { gear_1_1_3_i = {
  { id = "#11", name = "Void Sword", kind = "weapon", slots = 2, used = 0, mw = 0 },
  { id = "#12", name = "Void Sword", kind = "weapon", slots = 2, used = 1, mw = 1 },
} })
assert(state.get().gear == nil, "partial gear snapshot applied")
protocol.on_gmcp("Craft.Gear", { gear_1_2_3_e = {
  { id = "grand_shock", kind = "weapon", effect = "shock", tier = 5, rank = 94, cost = "1 prime", known = 0 },
  { id = "minor_flame", kind = "weapon", effect = "fire", tier = 2, rank = 21, cost = "2 ess", known = 1 },
  { id = "minor_keen", kind = "weapon", effect = "edged", tier = 1, rank = 1, cost = "1 ess", known = 2 },
} })
protocol.on_gmcp("Craft.Gear", { gear_1_3_3_l = {} })

action(gear.masterwork, "Select", 2)()
assert(not action(gear.masterwork, "Confirm"))
action(gear.masterwork, "Preview")()
assert(sent[#sent] == "cmaster item #12")
protocol.on_gmcp("Craft.Gearquote", {
  request = "cmaster item #11", step = 1, cost = "stale quote", result = "MW 1",
})
assert(not action(gear.masterwork, "Confirm"))
protocol.on_gmcp("Craft.Gearquote", {
  request = "cmaster item #12", step = 2, cost = "7x Chaos Essence", result = "MW 2",
})
action(gear.masterwork, "Confirm")()
assert(sent[#sent - 1] == "cmaster item #12 2 confirm")
assert(not action(gear.masterwork, "Confirm"))

action(gear.enchant, "Select", 2)()
local enchant_text = table.concat(gear.enchant.lines(106), "\n")
local keen = assert(enchant_text:find("Minor Keen", 1, true))
local flame = assert(enchant_text:find("Minor Flame", 1, true))
local grand = assert(enchant_text:find("Grand Shock", 1, true))
assert(flame < keen and keen < grand, "known enchantments should precede unknown ones")
assert(enchant_text:match("Minor Keen[^\n]+Runa"))
assert(enchant_text:match("Grand Shock[^\n]+Scroll needed"))
local C = pagelib.C
assert(enchant_text:find(C.bright_white .. "Minor Flame", 1, true))
assert(enchant_text:find(C.gray .. "Minor Keen", 1, true))
assert(enchant_text:find(C.bright_white .. "Grand Shock", 1, true))
assert(enchant_text:find(C.bright_cyan .. "Runa", 1, true))
assert(enchant_text:find(C.bright_green .. "Known", 1, true))
assert(enchant_text:find(C.bright_red .. "Scroll needed", 1, true))
action(gear.enchant, "Select", 2)()
action(gear.enchant, "Preview")()
local request = "cenchant preview chaos minor_flame on #12"
assert(sent[#sent] == request)
protocol.on_gmcp("Craft.Gearquote", {
  request = request, step = 2, used = 1, cost = "2x Chaos Essence, 1x T1 soul", result = "+2 fire",
})
action(gear.enchant, "Confirm")()
assert(sent[#sent - 1] == "cenchant chaos minor_flame expect 1 2 on #12")

action(gear.enchant, "Make rune")()
action(gear.enchant, "Preview")()
assert(sent[#sent] == "cenchant preview rune chaos minor_flame")
action(gear.enchant, "Fantasy")()
assert(not action(gear.enchant, "Preview"), "recipe learned in Chaos leaked into Fantasy")
assert(action(gear.enchant, "Select", 1))
enchant_text = table.concat(gear.enchant.lines(106), "\n")
assert(enchant_text:find("Minor Keen", 1, true) < enchant_text:find("Minor Flame", 1, true),
  "enchantments should be ordered by learned status for the selected realm")

state.get().materials = {
  { name = "Abyss Gas", qty = 1, category = "Raw", realm = "Chaos", grades = "0,1,0,0,0,0" },
  { name = "Void Crystal", qty = 4, category = "Refined", realm = "Chaos", grades = "2,0,2,0,0,0" },
}
local rendered = table.concat(inventory.lines(80), "\n")
assert(rendered:find(C.bright_white .. "Abyss Gas", 1, true))
assert(rendered:find(C.gray .. "Void Crystal", 1, true), "a quality row consumed the next stripe")
local text = rendered:gsub("\27%[[%d;]*m", "")
assert(text:match("Void Crystal%s+4%s+Refined[^\n]*\n%s+2x crude, 2x average"))
assert(not text:find("Quality spread", 1, true))

local compact = {}
pagelib.add_table(compact, 24, {
  { title = "Item", w = "*" }, { title = "Rank", w = 8 }, { title = "State", w = 12 },
}, {
  { "First", 1, C.green .. "Ready" .. pagelib.RESET },
  { "Second", 2, "Waiting" },
})
assert(compact[2]:find(C.bright_white .. "First", 1, true))
assert(compact[4]:find(C.green .. "Ready", 1, true))
assert(compact[5]:find(C.gray .. "Second", 1, true))

-- A cell with colours of its own keeps them, and the rest of it is striped.
local mixed = {}
pagelib.add_table(mixed, 60, { { title = "Item", w = "*" }, { title = "State", w = 20 } }, {
  { "First", "2x " .. C.green .. "good" .. pagelib.RESET .. ", 1x" },
  { "Second", "2x " .. C.green .. "good" .. pagelib.RESET .. ", 1x" },
})
assert(mixed[2]:find(C.bright_white .. "2x " .. C.green .. "good" .. pagelib.RESET
  .. C.bright_white .. ", 1x", 1, true), "plain parts take the first stripe")
assert(mixed[3]:find(C.gray .. "2x " .. C.green .. "good" .. pagelib.RESET
  .. C.gray .. ", 1x", 1, true), "and the second")

-- Both gear tabs fetch the gear again once it is old, and only then.
for _, page in ipairs({ gear.masterwork, gear.enchant }) do
  now = now + 10
  local count = #sent
  page.open()
  assert(#sent == count, "gear fetched a moment ago is kept")
  now = now + 20
  page.open()
  assert(#sent == count + 1 and sent[#sent] == "cgear gmcp", "old gear is fetched again")
  now = now - 10
end

-- The width of the one column that takes what the others leave.
assert(pagelib.flexible_width(80, { { w = "*" }, { w = 9 }, { w = 12 } }) == 57)
assert(pagelib.flexible_width(10, { { w = "*" }, { w = 9 }, { w = 12 } }) == 0)
print("Crafting gear previews, exact item selection and material grade totals: PASS")
