local line, pos, selected, hidden, menu_open, connected = "", nil, false, false, false, true
package.loaded.menu = { is_open = function() return menu_open end }
local configure
package.loaded.command = {
  register = function(spec)
    assert(spec.name == "/autocomplete" and spec.accepts_args)
    configure = spec.handler
    return 17
  end,
  unregister = function(id) assert(id == 17); configure = nil end,
}
mud = {
  connected = function() return connected end,
  server_echo = function() return hidden end,
}
input = {
  text = function() return line end,
  cursor = function() return pos or select(2, line:gsub("[^\128-\191]", "")) + 1 end,
  line_count = function() return line:find("\n") and 2 or 1 end,
  selection = function() if selected then return 1, 2 end end,
  set_text = function(value) line = value end,
}
local function load() return dofile("generic/autocomplete.lua") end
local m, other = load(), load()
local checks = 0
local function press(want, plugin)
  local changed = line ~= want
  assert((plugin or m).complete() == changed)
  assert(line == want, "unexpected text: " .. line)
  checks = checks + 1
end
local add = m.on_user_input
add("buy dagger")
add("buy sword")
add("buy dagger")
add("buy")
line = "buy"
press("buy", other)
press("buy dagger")
press("buy sword")
press("buy")
press("buy dagger")
line = "buy s"
press("buy sword")
line = "b.y"
press("b.y")
line = ""
press("")
line = "buy"
pos = 2
press("buy")
pos, selected = nil, true
press("buy")
selected, menu_open = false, true
press("buy")
menu_open, hidden = false, true
add("secret")
press("buy")
hidden = false
add("/login secret")
add("password secret")
add(" hidden")
add("long\nline")
add("control\r")
for _, prefix in ipairs({"sec", "/lo", "pas", " h", "lon", "con", "buy\nx"}) do
  line = prefix
  press(prefix)
end
add("säg hej")
line = "sä"
press("säg hej")
m.on_disconnect()
line = "buy"
press("buy")
connected = false
add("buy potion")
connected = true
press("buy")
add("oldest")
for i = 1, 500 do add("cmd " .. i) end
line = "old"
press("old")
line = "cmd"
press("cmd 500")
m.on_unload()
line = "cmd"
press("cmd")
add("look at sword")
add("look at sword")
add("look at dagger")
line = "loo"
press("look at sword")
press("look at dagger")
press("loo")
add("inventory")
add("look at dagger")
add("inventory")
line = ""
press("")
add("look at dagger")
for i = 1, 5 do add("look at sword") end
add("inventory")
press("look at dagger")
press("")
line = "loo"
press("look at dagger")
press("look at sword")
press("loo")
add(" password")
line = ""
press("")
for i = 1, 500 do add("wait") end
add("inventory")
press("")
add("look at spear")
line = "loo"
press("look at spear")
m.on_connect()
line = "loo"
press("loo")
m.on_load()
for _, value in ipairs({"/pushn set fake fake", "look;password fake",
    "who| /AutoLogin set fake fake", "inv; PASS fake", "say hi;/pushn set fake fake",
    "/autocomplete status", "lookxpassword fake", "lookxchangepassword fake fake",
    "say my Password1 is fake", "/alias L connect bob fake", "/alias L=login bob fake",
    "alias L connect bob fake", "look; /alias L connect bob fake",
    string.rep("y", 257)}) do
  add(value)
  line = value:sub(1, 2)
  press(line)
end
add("get token")
line = "get"
press("get token")
for _, value in ipairs({"say we connect the pipes", "tell bob login later",
    "/alias gs get sword", "compass", "aliases", string.rep("z", 256)}) do
  add(value)
  line = value:sub(1, #value - 1)
  press(value)
end
configure("clear")
line = "get"
press("get")
configure(" OFF ")
add("get dagger")
press("get")
configure("on")
press("get")
add("get sword")
press("get sword")
configure("status")
m.on_unload()
assert(not configure)
print("autocomplete: " .. checks .. " passed")
