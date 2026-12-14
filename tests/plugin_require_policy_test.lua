package.path = "tests/support/?.lua;" .. package.path

local policy = require("plugin_require")
local failures = 0

local function check(name, ok, detail)
  print("CASE " .. name .. ": " .. (ok and "PASS" or "FAIL") ..
    (detail and (" - " .. tostring(detail)) or ""))
  if not ok then failures = failures + 1 end
end

local old_mapview = [[
local bit = require("bit")
]]
local old_calls = policy.literal_requires(old_mapview)
local old_ok, old_error = policy.check(old_calls[1].name, nil)
check("old mapview require bit is rejected",
  #old_calls == 1 and old_calls[1].name == "bit" and not old_ok
    and old_error == "plugin module is not allowed")

local allow_ok = policy.check("command", nil)
local dotted_ok, dotted_path = policy.check("pages.market", "3scapes/crafting")
local missing_ok = policy.check("pages.missing", "3scapes/crafting")
local escape_ok, escape_error = policy.check("../state", "3scapes/crafting")
check("single-file facade allowlist matches loader", allow_ok == true)
check("directory dotted name resolves inside root",
  dotted_ok == true and dotted_path == "3scapes/crafting/pages/market.lua")
check("missing directory module is rejected", missing_ok == false)
check("invalid directory module name is rejected",
  escape_ok == false and escape_error == "plugin module name is invalid")

local function read(path)
  local file, err = io.open(path, "rb")
  if not file then error(err, 0) end
  local contents = file:read("*a")
  file:close()
  return contents
end

local function exists(path)
  local file = io.open(path, "rb")
  if not file then return false end
  file:close()
  return true
end

local function plugin_root(path)
  local collection, first = path:match("^([^/]+)/([^/]+)/(.*)$")
  if (collection == "3scapes" or collection == "generic")
      and exists(collection .. "/" .. first .. "/init.lua") then
    return collection .. "/" .. first
  end
  local top_collection = path:match("^([^/]+)/[^/]+%.lua$")
  if top_collection == "3scapes" or top_collection == "generic" then return nil end
  error("source is not part of a plugin: " .. path, 0)
end

local rejected = {}
local intentional_soft_rejects = {
  ["3scapes/mapper.lua"] = { map = true },
  ["3scapes/mapview.lua"] = { map = true },
}
local observed_soft_rejects = {}
local intentional_dynamic_requires = {
  ["3scapes/autostepper/init.lua"] = true, -- AREAS maps to areas.chaossea.
  ["3scapes/guild_viking/util.lua"] = true, -- Optional private auto* modules.
  ["3scapes/guild_viking/pages/war.lua"] = true, -- Two popups.war_* boards.
}
local observed_dynamic_requires = {}
for _, path in ipairs(arg) do
  local root = plugin_root(path)
  for _, call in ipairs(policy.literal_requires(read(path))) do
    if call.dynamic then
      if intentional_dynamic_requires[path] then
        observed_dynamic_requires[path] = true
      else
        rejected[#rejected + 1] = string.format(
          "%s:%d: dynamic require is not audited", path, call.line)
      end
    else
      local ok, detail = policy.check(call.name, root)
      if not ok then
        local intentional = call.protected and intentional_soft_rejects[path]
          and intentional_soft_rejects[path][call.name]
        if intentional then
          observed_soft_rejects[path .. ":" .. call.name] = true
        else
          rejected[#rejected + 1] = string.format("%s:%d: require(%q): %s",
            path, call.line, call.name, detail)
        end
      end
    end
  end
end

check("known pcall fallbacks are still present",
  observed_soft_rejects["3scapes/mapper.lua:map"]
    and observed_soft_rejects["3scapes/mapview.lua:map"])
check("known dynamic require sites are still audited",
  observed_dynamic_requires["3scapes/autostepper/init.lua"]
    and observed_dynamic_requires["3scapes/guild_viking/util.lua"]
    and observed_dynamic_requires["3scapes/guild_viking/pages/war.lua"])
local area_ok = policy.check("areas.chaossea", "3scapes/autostepper")
local campaign_ok = policy.check("popups.war_campaign", "3scapes/guild_viking")
local battle_ok = policy.check("popups.war_battle", "3scapes/guild_viking")
check("dynamic public modules resolve inside their plugin roots",
  area_ok and campaign_ok and battle_ok)
check("all plugin requires obey the real loader policy", #rejected == 0,
  #rejected > 0 and table.concat(rejected, "\n") or nil)

if failures > 0 then os.exit(1) end
print("ALL PASS")
