local function get_push_notify(current)
  if current ~= pushn then pushn = current end
  return pushn
end

local pushn
return get_push_notify
