-- Static sandbox-global policy for production plugin Lua.
--
-- run_tests.sh passes every .lua file below 3scapes/ and generic/, including
-- directory-plugin modules. It deliberately excludes 3scapes/configs/: that
-- directory contains profile init/configuration code, not plugin-sandbox code.
-- tests/ is outside both production roots and is therefore excluded as well.

local failures = 0

local function check(name, ok, detail)
  print("CASE " .. name .. ": " .. (ok and "PASS" or "FAIL") ..
    (detail and (" - " .. tostring(detail)) or ""))
  if not ok then failures = failures + 1 end
end

local allowed_reads = {}
for _, name in ipairs({
  -- create_sandbox_env safe_globals (src/script/plugin.c).
  "assert", "error", "ipairs", "next", "pairs", "pcall", "print",
  "rawequal", "rawget", "rawset", "select", "setmetatable",
  "getmetatable", "tonumber", "tostring", "type", "unpack", "xpcall",
  "_VERSION", "table", "string", "math", "coroutine", "plugin", "mud",
  "ui", "trigger", "alias", "timer", "buffer", "input", "lera", "notify",
  "session", "recording", "mip", "gmcp", "mxp", "docs", "store", "map",
  "speedwalk", "ipc", "push", "clipboard",
  -- Additional values installed by create_sandbox_env.
  "os", "_G", "require", "ferry", "tool",
}) do
  allowed_reads[name] = true
end

local function shell_quote(value)
  return "'" .. tostring(value):gsub("'", "'\\''") .. "'"
end

local luajit = assert(arg[1], "usage: plugin_global_policy_test.lua LUAJIT FILE...")
local luajit_dir = assert(luajit:match("^(.*)/[^/]+$"), "LuaJIT path must include a directory")

local function accesses(path)
  -- The checkout-local LuaJIT binary is not installed under its compiled
  -- prefix, so make its own jit/bcsave.lua visible to the -bl command.
  local command = "LUA_PATH=" .. shell_quote(luajit_dir .. "/?.lua;;") .. " "
    .. shell_quote(luajit) .. " -bl " .. shell_quote(path) .. " 2>&1"
  local pipe, err = io.popen(command, "r")
  if not pipe then return nil, err end
  local output = pipe:read("*a")
  pipe:close()
  if not output:find("%-%- BYTECODE %-%-") then
    return nil, "bytecode listing failed:\n" .. output
  end

  local result, source_line = {}, 0
  for line in output:gmatch("[^\n]+") do
    local header_line = line:match("^%-%- BYTECODE %-%- .-:(%d+)%-")
    if header_line then source_line = tonumber(header_line) end
    local op, name = line:match("%s(GGET)%s+.-;%s+\"([^\"]+)\"")
    if not op then
      op, name = line:match("%s(GSET)%s+.-;%s+\"([^\"]+)\"")
    end
    if op then
      result[#result + 1] = { op = op, name = name, line = source_line }
    end
  end
  return result
end

local function violations(path)
  local found, err = accesses(path)
  if not found then return nil, err end
  local result, seen = {}, {}
  for _, access in ipairs(found) do
    local invalid = access.op == "GSET"
      or (access.op == "GGET" and not allowed_reads[access.name])
    local key = access.op .. "\0" .. access.name .. "\0" .. access.line
    if invalid and not seen[key] then
      seen[key] = true
      result[#result + 1] = access
    end
  end
  return result
end

local function has(list, op, name)
  if not list then return false end
  for _, access in ipairs(list) do
    if access.op == op and access.name == name then return true end
  end
  return false
end

-- These fixtures preserve the pre-fix forms. They prove the policy catches
-- each runtime-only bug instead of merely blessing the current source tree.
local old_colour = assert(violations("tests/fixtures/plugin_globals/old_colour_note.lua"))
check("old war saga ColourNote read is rejected",
  has(old_colour, "GGET", "ColourNote"))

local old_deadmans = assert(violations("tests/fixtures/plugin_globals/old_deadmans_pushn.lua"))
check("old deadmans forward-local bug is rejected",
  has(old_deadmans, "GGET", "pushn") and has(old_deadmans, "GSET", "pushn"))

local old_comma = assert(violations("tests/fixtures/plugin_globals/old_comma_k.lua"))
check("old comma global write is rejected",
  has(old_comma, "GGET", "k") and has(old_comma, "GSET", "k"))

local rejected = {}
for i = 2, #arg do
  local path = arg[i]
  local found, err = violations(path)
  if not found then
    rejected[#rejected + 1] = path .. ": " .. err
  else
    for _, access in ipairs(found) do
      local reason = access.op == "GSET" and "global write"
        or "global is unavailable in the plugin sandbox"
      rejected[#rejected + 1] = string.format("%s:%d: %s %s: %s",
        path, access.line, access.op, access.name, reason)
    end
  end
end

check("all plugin globals obey the real sandbox policy", #rejected == 0,
  #rejected > 0 and table.concat(rejected, "\n") or nil)

if failures > 0 then os.exit(1) end
print("ALL PASS")
