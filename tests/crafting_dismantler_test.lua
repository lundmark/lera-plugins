-- Craft.Jobs carries the Dismantler: list `d` (the piece at work and the
-- trays) and, in the closing `l` frame after queue_total and queue_cap, the
-- queue size, pieces queued, total ETA (active seconds) and average quality
-- (band x10, 0-50) (players/skuggis/crafting include/gmcp.h).
package.path = "3scapes/crafting/?.lua;" .. package.path
lera = { time = function() return 1000 end }

local protocol = require("protocol")
local state = require("state")
protocol.on_apply(function(sub, m) state.apply(sub, m) end)

-- Batched: rows in `d`, the summary in the trailer.
protocol.reset_connection()
assert(protocol.on_gmcp("Craft.Jobs", { jobs_a1_1_2_d = {
  { name = "a rusty sword", left = 300, total = 600, ready = 0, out = "" },
  { name = "12 finished", left = 0, total = 0, ready = 1, out = "2 Pulsating Meat" },
} }))
assert(protocol.on_gmcp("Craft.Jobs", { jobs_a1_2_2_l = { 0, 15, 50, 38, 27000, 23 } }))
local s = state.get()
assert(#s.dismantler == 2, "dismantler rows not applied")
assert(s.dismantler_slots == 50 and s.dismantler_queued == 38, "queue size or count missing")
assert(s.dismantler_eta == 27000 and s.dismantler_quality == 23, "eta or quality missing")

-- An older server sends a two-value trailer: still accepted, zeros.
assert(protocol.on_gmcp("Craft.Jobs", { jobs_a2_1_1_l = { 0, 15 } }))
s = state.get()
assert(s.dismantler_slots == 0 and s.dismantler_queued == 0 and #s.dismantler == 0)

-- One-frame snapshot.
state.apply("Jobs", { full = 1, queue_cap = 15, dismantler_slots = 50, dismantler_queued = 38,
  dismantler_eta = 27000, dismantler_quality = 23, dismantler = {
    { name = "a rusty sword", left = 300, total = 600, ready = 0, out = "" },
    { name = "12 finished", left = 0, total = 0, ready = 1, out = "2 Pulsating Meat" },
  } })
local text = table.concat(require("pages.jobs").lines(72), "\n")
assert(text:find("Dismantler", 1, true), "no Dismantler section")
assert(text:find("38 of 50", 1, true), "piece count missing")
assert(text:find("[####......] fair", 1, true), "quality bar missing")
assert(text:find("7h 30m online", 1, true), "total time missing")
assert(text:find("a rusty sword", 1, true) and text:find("5m left", 1, true), "piece at work missing")
assert(text:find("2 Pulsating Meat", 1, true) and text:find("12 finished", 1, true), "trays missing")
assert(text:find("[Collect]", 1, true), "no collect action")

-- Long trays wrap at commas, nothing cut.
local many = {}
for i = 1, 12 do many[#many + 1] = i .. " Pulsating Meat Number " .. i end
state.apply("Jobs", { full = 1, dismantler_slots = 50, dismantler = {
  { name = "30 finished", ready = 1, out = table.concat(many, ", ") } } })
local page = require("pages.jobs").lines(72)
text = table.concat(page, "\n")
assert(text:find("12 Pulsating Meat Number 12", 1, true), "last tray material cut off")
for _, l in ipairs(page) do
  assert(require("pagelib").visible_width(l) <= 72, "line wider than the page: " .. l)
end

-- Nothing in it: the section still shows, with how to use it.
state.apply("Jobs", { full = 1, dismantler_slots = 50, dismantler = {} })
text = table.concat(require("pages.jobs").lines(72), "\n")
assert(text:find("Dismantler", 1, true), "empty Dismantler hidden")
assert(text:find("0 of 50", 1, true), "empty count missing")
assert(text:find("dismantle all", 1, true), "no hint how to feed it")
assert(not text:find("[Collect]", 1, true), "collect shown with nothing ready")

-- An older server sends no counts: the section shows anyway.
state.apply("Jobs", { full = 1 })
text = table.concat(require("pages.jobs").lines(72), "\n")
assert(text:find("Dismantler", 1, true), "Dismantler hidden without counts")
print("Dismantler jobs: PASS")
