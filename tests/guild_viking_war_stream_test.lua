package.path = "3scapes/guild_viking/?.lua;" .. package.path
ui = { dirty = function() end }
local S = require("state").S
local protocol = require("protocol")
protocol.gmcp_handler("BATTLE", require("handlers.kingdom")._gmcp.BATTLE)

local function send(data)
  data.guild = "viking"
  protocol.on_gmcp("Guild.War", data)
end

-- Each update also spans GMCP pages. Deliver the header only on page one.
local function batch(turn, offset, full, stamp)
  local rows = { { stamp = stamp or 100, turn = turn, offset = offset, total = 34 } }
  for i = offset + 1, math.min(34, offset + 6) do
    rows[#rows + 1] = { side = i <= 8 and "you" or "foe", type = "foe_hird",
      coord = "D1", bid = i, size = 10 + turn, label = "company " .. i, g = "A" }
  end
  send({ page = 1, pages = 2, full = full, active = 1, companies = { rows[1], rows[2] } })
  send({ page = 2, pages = 2, full = full, companies = { unpack(rows, 3) } })
end

send({ full = 1, active = 1, phase = "deploy", units = { { bid = 1, side = "you" } } })
assert(#S.battle.units == 1)
batch(0, 0)
assert(S.battle.units_pending and #S.battle.units == 1, "lost deployment while streaming")
batch(1, 6)
for _, offset in ipairs({ 6, 12, 18, 30, 24 }) do batch(1, offset) end
send({ war_points = 44 })
assert(S.battle.units_pending and #S.battle.units == 1, "mixed turns or duplicate rows")
batch(1, 0)
assert(not S.battle.units_pending and #S.battle.units == 34)
for i, u in ipairs(S.battle.units) do
  assert(u.bid == i and u.size == 11 and u.side == (i <= 8 and "you" or "foe"))
end
batch(1, 12)
assert(#S.battle.units == 34, "repeated cycle erased the board")
local board = S.battle.units
batch(2, 0)
send({ units = {} })
send({ war_points = 50 })
assert(S.battle.units_pending and S.battle.units == board and S.battle.turn == 2)
batch(1, 6)
assert(S.battle.turn == 2 and S.battle.units == board, "late chunk rewound the battle")
for _, offset in ipairs({ 6, 12, 18, 24, 30 }) do batch(2, offset) end
assert(not S.battle.units_pending and #S.battle.units == 34 and S.battle.units[1].size == 12)
batch(1, 12, 1)
assert(S.battle.units_pending and #S.battle.units == 0, "full reconnect retained old rows")
for _, offset in ipairs({ 0, 6, 18, 24, 30 }) do batch(1, offset, nil, 200) end
assert(S.battle.units_pending, "mixed snapshot stamps")
batch(1, 12, nil, 200)
assert(#S.battle.units == 34)
send({ turn = 2, companies = {}, units = { { bid = 5, side = "foe" } } })
assert(#S.battle.units == 1 and S.battle.units[1].bid == 5 and not S.battle.units_pending)
local empty = { { stamp = 300, turn = 3, offset = 0, total = 0 } }
send({ turn = 2, phase = "battle", companies = empty })
assert(S.battle.turn == 2 and #S.battle.units == 1, "chunk trumped explicit turn")
send({ turn = 3, phase = "deploy", companies = empty })
assert(S.battle.phase == "deploy" and #S.battle.units == 1, "chunk trumped explicit phase")
send({ turn = 3, phase = "battle", companies = empty })
assert(#S.battle.units == 0 and not S.battle.units_pending, "zero-company snapshot")
send({ companies = { { stamp = 301, turn = 3, offset = 0, total = 3 },
  { bid = 7 }, "bad row" } })
send({ companies = { { stamp = 301, turn = 3, offset = 2, total = 3 }, { bid = 9 } } })
assert(not S.battle.units_pending and #S.battle.units == 2 and S.battle.units[2].bid == 9)
send({ companies = empty })
assert(#S.battle.units == 2, "stale stamp erased completed roster")
send({ active = 0 })
assert(S.battle == nil)
print("Viking battle roster stream: PASS")
