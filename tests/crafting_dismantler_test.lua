-- Craft.Jobs carries the Dismantler: list `d` and the slot count as the
-- third value of the closing `l` frame (players/skuggis/crafting gmcp.h).
package.path = "3scapes/crafting/?.lua;" .. package.path
lera = { time = function() return 1000 end }

local protocol = require("protocol")
local state = require("state")
protocol.on_apply(function(sub, m) state.apply(sub, m) end)

-- Batched: rows in `d`, slots in the trailer.
protocol.reset_connection()
assert(protocol.on_gmcp("Craft.Jobs", { jobs_a1_1_2_d = {
  { name = "a rusty sword", left = 5400, total = 10800, ready = 0, out = "" },
  { name = "a bone ring", left = 0, total = 10800, ready = 1, out = "2 Pulsating Meat" },
} }))
assert(protocol.on_gmcp("Craft.Jobs", { jobs_a1_2_2_l = { 0, 15, 3 } }))
local s = state.get()
assert(#s.dismantler == 2, "dismantler rows not applied")
assert(s.dismantler_slots == 3, "slot count not read from the trailer")

-- An older server sends a two-value trailer: still accepted, no slots.
assert(protocol.on_gmcp("Craft.Jobs", { jobs_a2_1_1_l = { 0, 15 } }))
assert(state.get().dismantler_slots == 0 and #state.get().dismantler == 0)

-- One-frame snapshot.
state.apply("Jobs", { full = 1, queue_cap = 15, dismantler_slots = 2, dismantler = {
  { name = "a rusty sword", left = 5400, total = 10800, ready = 0, out = "" },
  { name = "a bone ring", left = 0, total = 10800, ready = 1, out = "2 Pulsating Meat" },
} })
local text = table.concat(require("pages.jobs").lines(72), "\n")
assert(text:find("Dismantler", 1, true), "no Dismantler section")
assert(text:find("2 of 2 slots", 1, true), "slot use missing")
assert(text:find("a rusty sword", 1, true) and text:find("1h 30m online", 1, true),
  "chewing piece or its active time missing")
assert(text:find("2 Pulsating Meat", 1, true), "tray contents missing")
assert(text:find("[Collect]", 1, true), "no collect action")

-- Nothing in it: the section still shows, with how to use it.
state.apply("Jobs", { full = 1, dismantler_slots = 1, dismantler = {} })
text = table.concat(require("pages.jobs").lines(72), "\n")
assert(text:find("Dismantler", 1, true), "empty Dismantler hidden")
assert(text:find("0 of 1 slots", 1, true), "empty slot count missing")
assert(text:find("dismantle all", 1, true), "no hint how to feed it")
assert(not text:find("[Collect]", 1, true), "collect shown with nothing ready")

-- An older server sends no slot count: the section shows anyway.
state.apply("Jobs", { full = 1 })
text = table.concat(require("pages.jobs").lines(72), "\n")
assert(text:find("Dismantler", 1, true), "Dismantler hidden without a slot count")
print("Dismantler jobs: PASS")
