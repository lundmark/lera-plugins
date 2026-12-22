# Command history completion

In your profile's `init.lua`, load
the plugin and choose a shortcut. Lera keeps key bindings in profile code.

```lua
assert(plugin.load("/path/to/lera-plugins/generic/autocomplete.lua"))
assert(bind.add("alt+left", function()
  local ac = plugin.get("autocomplete")
  if ac then ac.complete() end
end))
```

Try entering `look at sword` and then `look at dagger`. Type `loo` and
press Alt+Left. Each press fills the next match, then restores
`loo`. Press Enter to submit. Editing the text starts a new search.

The plugin ranks matches using the last 500 eligible submissions. Commands
that followed your last command at least twice come first, ordered by how
often they followed it. Remaining ties use frequency, then recency.
With an empty prompt, only repeated sequences qualify. For example, after
twice typing `kill orc` followed by `get all from corpse`, try Alt+Left
after your next `kill orc`. Nothing runs until you press Enter.

Matching is literal and case-sensitive. The cursor must be at the end of a
single line with no selection. Completion pauses in menus and
while the server requests hidden input. Choose a free key your client
receives. A binding takes over that key even if there is no match.

The plugin remembers up to 500 distinct commands from manual input in this
connection. It starts empty and clears on disconnect or plugin unload.
It skips hidden input, leading whitespace, control characters, lines of
4096 bytes or more and common credential commands. Prefix a private line
with a space to exclude it from this plugin. Lera's own history is separate.
