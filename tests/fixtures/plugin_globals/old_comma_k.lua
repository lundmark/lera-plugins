local function comma(n)
  local s = tostring(math.floor(n or 0))
  repeat s, k = s:gsub("^(%-?%d+)(%d%d%d)", "%1,%2") until k == 0
  return s
end

return comma
