-- Shared countdown text for the campaign page and map popup.
local M = {}

local function eta_text(secs)
  secs = math.max(0, math.floor(secs or 0))
  if secs >= 3600 then
    return string.format("%dh%02dm", math.floor(secs / 3600), math.floor((secs % 3600) / 60))
  elseif secs >= 60 then
    return string.format("%dm", math.floor(secs / 60))
  end
  return string.format("%ds", secs)
end

-- march_at values are server timestamps; clock_off maps client time onto them.
function M.server_now(wm, now)
  return (now or os.time()) + ((wm and wm.clock_off) or 0)
end

-- Seconds left until a server timestamp, or 0 when unset or already passed.
function M.remaining(wm, at, now)
  if (at or 0) <= 0 then return 0 end
  return math.max(0, at - M.server_now(wm, now))
end

function M.support_lines(wm, now)
  local lines = {}
  for _, u in ipairs(wm.units or {}) do
    local left = M.remaining(wm, u.march_at, now)
    if (u.kind == "ally" or u.kind == "detach") and left > 0 then
      -- The server compacts zero-valued coordinates out of the record.
      local sq = string.char(65 + (u.tc or 0)) .. tostring((u.tr or 0) + 1)
      lines[#lines + 1] = string.format("%s %s marching to %s -- next tile in %s",
        u.kind == "ally" and "Ally" or "Detachment", u.id, sq, eta_text(left))
    end
  end
  return lines
end

function M.hint(wm, now)
  local eta = wm.march_eta or 0
  if (wm.march_at or 0) > 0 then eta = M.remaining(wm, wm.march_at, now) end
  if (wm.pending or 0) ~= 0 then return "A battle awaits -- 'vcampaign fight'" end
  if wm.hold_round == 1 then
    if eta > 0 then return "Holding round -- resolves in " .. eta_text(eta) end
    return "Holding round -- resolving"
  end
  if eta > 0 then return "On the march -- next tile in " .. eta_text(eta) end
  if #M.support_lines(wm, now) > 0 then return "Holding -- support marching" end
  return "Holding -- 'vcampaign move <sq>'"
end

return M
