package.path = "3scapes/crafting/?.lua;" .. package.path

local sent, printed, saved, dispatch = {}, {}, nil, nil
local drop = "Something glints among the remains -- a Ironwood Longbow recipe scroll!"
local delivered = "You tuck it away; it is bound to you."

mud = { send = function(command) sent[#sent + 1] = command; return true end }
buffer = { color_print = function(_, _, message) printed[#printed + 1] = message end }
store = {
  load = function() end,
  get = function() return saved end,
  set = function(data) saved = data; return true end,
  save = function() return true end,
}
timer = { every = function() return 1 end, cancel = function() end }
package.loaded.command = {
  register = function(spec) dispatch = spec.handler; return 1 end,
  unregister = function() end,
}
package.loaded.protocol = {
  on_apply = function() end,
  subscribe = function() end,
  unsubscribe = function() end,
  reset_connection = function() end,
}
package.loaded.wm = {}

local crafting = require("init")
local window = require("window")
crafting.on_load()

local function receive(text)
  assert(crafting.on_line(text) == text, "preserve the server's notice")
end

receive(drop .. " " .. delivered)
assert(#sent == 0, "off by default")
assert(printed[#printed]:find("read Ironwood Longbow scroll", 1, true))
dispatch("autoread on")
assert(saved.auto_read == true)

receive("\27[37m" .. drop .. " " .. delivered .. "\27[0m")
assert(#sent == 1 and sent[1] == "read Ironwood Longbow scroll")
receive("Something glints among the remains -- a Hellforged Plate")
receive("Two-Handed Sword recipe scroll! You tuck it away;")
assert(#sent == 1, "wait for the delivery confirmation")
receive("it is bound to you.")
assert(#sent == 2 and sent[2] == "read Hellforged Plate Two-Handed Sword scroll")

receive("Something glints among the")
receive("remains -- an Ironwood Longbow")
receive("recipe scroll! " .. delivered)
assert(#sent == 3 and sent[3] == "read Ironwood Longbow scroll")
receive("Darkness tells you: " .. drop .. " " .. delivered)
receive("Something glints among the remains -- a Foo; quit recipe scroll! " .. delivered)
receive(drop)
crafting.on_disconnect()
receive(delivered)
assert(#sent == 3, "reject unrelated, unsafe, or incomplete notices")

crafting.on_unload()
crafting.on_load()
receive(drop .. " " .. delivered)
assert(#sent == 4, "persist setting across plugin reloads")
dispatch("autoread off")
receive(drop .. " " .. delivered)
assert(#sent == 4 and saved.auto_read == false)

local drawn
lera = { render_pass = function() return "local" end }
ui = {
  dirty = function() end,
  rect = function(_, y) return y end,
  text_ansi = function(y, text) drawn[y] = text end,
}
local rect = {
  w = function() return 90 end, h = function() return 20 end,
  x = function() return 0 end, y = function() return 0 end,
}
local function checkbox_row(checked)
  drawn = {}
  window.render(rect)
  for y, text in pairs(drawn) do
    if text:find("Auto-read recipe scrolls", 1, true) then
      assert(text:find(checked and "[x]" or "[ ]", 1, true), "checkbox state")
      return y
    end
  end
  error("missing Automation checkbox")
end

window.set_page("automation")
local checkbox = checkbox_row(false)
assert(window.on_pointer({ kind = "down", button = "left", x = 1, y = checkbox }))
assert(saved.auto_read == true and #sent == 4, "click saves locally without a server command")
checkbox_row(true)
receive(drop .. " " .. delivered)
assert(#sent == 5 and sent[5] == "read Ironwood Longbow scroll")
dispatch("autoread off")
checkbox_row(false)

-- Every notice below is shown to the player, and nothing is sent for it.
dispatch("autoread on")
local before = #sent
local function last_print() return printed[#printed] end

-- A notice that stops at the scroll's name says nothing of who holds it, so it
-- is announced but not read, as soon as another line shows that it ended.
receive(drop)
assert(not last_print():find("Ironwood Longbow", 1, true), "the rest may still come")
receive("You deal a crushing blow.")
assert(last_print():find("Recipe scroll dropped: Ironwood Longbow", 1, true),
  "a notice without the delivery is still announced")
receive(delivered)
assert(#sent == before, "the delivery alone completes nothing")

-- One that ends early does not swallow the next.
receive(drop)
receive("Something glints among the remains -- a Silk Robe recipe scroll! " .. delivered)
assert(printed[#printed]:find("Ironwood Longbow", 1, true), "the first is announced")
assert(#sent == before + 1 and sent[#sent] == "read Silk Robe scroll", "and the second read")

-- Other wording after the name is announced too.
receive(drop .. " It is yours.")
assert(last_print():find("Ironwood Longbow", 1, true) and #sent == before + 1)

-- A name that cannot go into a command is announced without one.
receive("Something glints among the remains -- a Sword: Ash/Oak recipe scroll! " .. delivered)
assert(last_print():find("Sword: Ash/Oak", 1, true) and not last_print():find("(read", 1, true))
assert(#sent == before + 1, "an unusual name is never sent")

-- Saving keeps what else is stored.
saved.other_setting = 7
dispatch("autoread off")
assert(saved.other_setting == 7 and saved.auto_read == false, "keep other saved settings")
print("crafting_scroll_test: PASS")
