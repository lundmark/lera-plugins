local M = {}

local host_require = require
local allowed = {
  command = true,
  wm = true,
  menu = true,
  url_links = true,
}

local function source_exists(path)
  local file = io.open(path, "rb")
  if not file then return false end
  file:close()
  return true
end

local function valid_module_name(name)
  if name == "" or name:sub(1, 1) == "." or name:sub(-1) == "."
      or name:find("..", 1, true) then
    return false
  end
  for i = 1, #name do
    local byte = name:byte(i)
    local valid = (byte >= 48 and byte <= 57)
      or (byte >= 65 and byte <= 90)
      or (byte >= 97 and byte <= 122)
      or byte == 95 or byte == 45 or byte == 46
    if not valid then return false end
  end
  return true
end

function M.check(name, root)
  if allowed[name] then return true end
  if not root then return false, "plugin module is not allowed" end
  if type(name) ~= "string" or not valid_module_name(name) then
    return false, "plugin module name is invalid"
  end
  local path = root .. "/" .. name:gsub("%.", "/") .. ".lua"
  if not source_exists(path) then
    return false, "plugin module does not resolve inside plugin directory: " .. path
  end
  return true, path
end

local function make_require(root, modules)
  return function(name)
    local ok, detail = M.check(name, root)
    if not ok then error(detail, 2) end
    if modules and rawget(modules, name) ~= nil then return modules[name] end
    if allowed[name] then
      -- The C loader resolves facades through trusted _G.require, so their own
      -- dependencies are not evaluated with the plugin's restricted closure.
      local plugin_require = _G.require
      _G.require = host_require
      local loaded, result = pcall(host_require, name)
      _G.require = plugin_require
      if not loaded then error(result, 2) end
      return result
    end
    return host_require(name)
  end
end

function M.single_file(modules)
  return make_require(nil, modules)
end

function M.directory(root, modules)
  return make_require(root, modules)
end

-- Host-side test code still needs ordinary require() to load the plugin entry
-- and its assertions. Calls originating in plugin code use the real policy.
function M.test_env(root, modules)
  local plugin_require = make_require(root, modules)
  return function(name)
    local caller = debug.getinfo(2, "S")
    local source = caller and caller.source or ""
    if source:match("^@?tests/") or source:match("/tests/") then
      return host_require(name)
    end
    return plugin_require(name)
  end
end

local function long_bracket(source, at)
  if source:sub(at, at) ~= "[" then return nil end
  local equals = source:sub(at):match("^%[(=*)%[")
  if equals == nil then return nil end
  local open_len = #equals + 2
  local close = "]" .. equals .. "]"
  local finish = source:find(close, at + open_len, true)
  return finish and (finish + #close), finish and source:sub(at + open_len, finish - 1)
end

local function tokens(source)
  local out = {}
  local i, line = 1, 1
  while i <= #source do
    local c = source:sub(i, i)
    if c:match("%s") then
      if c == "\n" then line = line + 1 end
      i = i + 1
    elseif source:sub(i, i + 1) == "--" then
      local finish = long_bracket(source, i + 2)
      if finish then
        local text = source:sub(i, finish - 1)
        local _, count = text:gsub("\n", "")
        line = line + count
        i = finish
      else
        local newline = source:find("\n", i + 2, true)
        if not newline then break end
        line = line + 1
        i = newline + 1
      end
    elseif c == "'" or c == '"' then
      local start, quote, start_line = i, c, line
      i = i + 1
      while i <= #source do
        local current = source:sub(i, i)
        if current == "\\" then
          if source:sub(i + 1, i + 1) == "\n" then line = line + 1 end
          i = i + 2
        elseif current == quote then
          i = i + 1
          break
        else
          if current == "\n" then line = line + 1 end
          i = i + 1
        end
      end
      local literal = source:sub(start, i - 1)
      local value = assert(loadstring("return " .. literal))()
      out[#out + 1] = { kind = "string", value = value, line = start_line }
    elseif c == "[" then
      local finish, value = long_bracket(source, i)
      if finish then
        out[#out + 1] = { kind = "string", value = value, line = line }
        local _, count = source:sub(i, finish - 1):gsub("\n", "")
        line = line + count
        i = finish
      else
        out[#out + 1] = { kind = c, value = c, line = line }
        i = i + 1
      end
    elseif c:match("[A-Za-z_]") then
      local finish = i + 1
      while source:sub(finish, finish):match("[A-Za-z0-9_]") do finish = finish + 1 end
      out[#out + 1] = {
        kind = "identifier",
        value = source:sub(i, finish - 1),
        line = line,
      }
      i = finish
    else
      out[#out + 1] = { kind = c, value = c, line = line }
      i = i + 1
    end
  end
  return out
end

function M.literal_requires(source)
  local found = {}
  local list = tokens(source)
  for i, token in ipairs(list) do
    local name
    local dynamic = false
    local protected = false
    if token.value == "require" then
      if list[i + 1] and list[i + 1].value == "(" and list[i + 2] then
        if list[i + 2].kind == "string" then name = list[i + 2] else dynamic = true end
      elseif list[i + 1] and list[i + 1].kind == "string" then
        name = list[i + 1]
      end
    elseif token.value == "pcall" and list[i + 1] and list[i + 1].value == "("
        and list[i + 2] and list[i + 2].value == "require"
        and list[i + 3] and list[i + 3].value == "," and list[i + 4] then
      if list[i + 4].kind == "string" then name = list[i + 4] else dynamic = true end
      protected = true
    end
    if name then
      found[#found + 1] = { name = name.value, line = name.line, protected = protected }
    elseif dynamic then
      found[#found + 1] = { line = token.line, protected = protected, dynamic = true }
    end
  end
  return found
end

return M
