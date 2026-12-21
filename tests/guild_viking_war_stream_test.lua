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
assert(S.battle.units_pending and #S.battle.units == 0)
batch(1, 6)
for _, offset in ipairs({ 6, 12, 18, 30, 24 }) do batch(1, offset) end
send({ war_points = 44 })
assert(S.battle.units_pending and #S.battle.units == 0, "mixed turns or duplicate rows")
batch(1, 0)
assert(not S.battle.units_pending and #S.battle.units == 34)
for i, u in ipairs(S.battle.units) do
  assert(u.bid == i and u.size == 11 and u.side == (i <= 8 and "you" or "foe"))
end
batch(1, 12)
assert(#S.battle.units == 34, "repeated cycle erased the board")
batch(1, 12, 1)
assert(S.battle.units_pending and #S.battle.units == 0, "full reconnect retained old rows")
for _, offset in ipairs({ 0, 6, 18, 24, 30 }) do batch(1, offset, nil, 200) end
assert(S.battle.units_pending, "mixed snapshot stamps")
batch(1, 12, nil, 200)
assert(#S.battle.units == 34)
send({ turn = 2, companies = {}, units = { { bid = 5, side = "foe" } } })
assert(#S.battle.units == 1 and S.battle.units[1].bid == 5 and not S.battle.units_pending)
send({ active = 0 })
assert(S.battle == nil)
print("Viking battle roster stream: PASS")
