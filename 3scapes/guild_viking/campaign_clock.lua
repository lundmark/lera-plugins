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

function M.support_lines(wm, now)
  local lines = {}
  now = now or os.time()
  for _, u in ipairs(wm.units or {}) do
    if (u.kind == "ally" or u.kind == "detach") and (u.march_at or 0) > 0 then
      local sq = string.char(65 + u.tc) .. tostring(u.tr + 1)
      lines[#lines + 1] = string.format("%s %s marching to %s -- next tile in %s",
        u.kind == "ally" and "Ally" or "Detachment", u.id, sq, eta_text(u.march_at - now))
    end
  end
  return lines
end

function M.hint(wm, now)
  local eta = wm.march_eta or 0
  if (wm.march_at or 0) > 0 then eta = wm.march_at - (now or os.time()) end
  if (wm.pending or 0) ~= 0 then return "A battle awaits -- 'vcampaign fight'" end
  if wm.hold_round == 1 then return "Holding round -- resolves in " .. eta_text(eta) end
  if (wm.march_at or 0) > 0 or eta > 0 then
    return "On the march -- next tile in " .. eta_text(eta)
  end
  if #M.support_lines(wm, now) > 0 then return "Holding -- support marching" end
  return "Holding -- 'vcampaign move <sq>'"
end

return M
