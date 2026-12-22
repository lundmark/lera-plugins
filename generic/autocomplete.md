# Command history completion

In your profile's `init.lua`, after adding the generic plugin path, load
the plugin and choose a shortcut. Lera keeps key bindings in profile code.

```lua
assert(plugin.load("autocomplete"))
assert(bind.add("alt+left", function()
  local ac = plugin.get("autocomplete")
  if ac then ac.complete() end
end))
```

Try entering `look at sword` and then `look at dagger`. Type `loo` and
press Alt+Left. Each press fills the next match, newest first, then restores
`loo`. Press Enter to submit. Editing the text starts a new search.

Matching is literal and case-sensitive. The cursor must be at the end of a
nonempty single line with no selection. Completion pauses in menus and
while the server requests hidden input. Choose a free key your client
receives. A binding takes over that key even if there is no match.

The plugin remembers up to 500 distinct commands from manual input in this
connection. It starts empty and clears on disconnect or plugin unload.
It skips hidden input, leading whitespace, control characters, lines of
4096 bytes or more and common credential commands. Prefix a private line
with a space to exclude it from this plugin. Lera's own history is separate.
