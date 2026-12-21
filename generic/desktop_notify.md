# Desktop alerts

Load this optional plugin alongside `push_notify`. It mirrors the text of
accepted Pushover requests on this computer, including disconnects. The same
channel toggles, grace period and rate limits apply. A network delivery failure
after submission does not cancel the local notification. Alerts may appear
on the lock screen. Message text passes through local process arguments.

## Setup

Use a Lera build with `tool.register`, Python 3.8+ and the updated
`push_notify` plugin. Linux needs `notify-send` and a desktop notification
service. macOS uses `osascript`. Windows needs Windows PowerShell, a build
accepting drive-letter working directories, and the launcher installed with
`py -m pip install ./tools/desktop_notify` from this repository. Use its
absolute `lera-notify.exe` path for the executable below on Windows.

In the profile's init.lua, after configuring the plugin search path and
loading push_notify, add the following with your own helper path.

```lua
assert(tool.register("desktop_notify", {
  executable = "/path/to/lera-plugins/tools/desktop_notify/lera_notify.py",
  timeout = 8,
}))
assert(plugin.load("desktop_notify"))
```

Restart the profile to register the helper. Register only the dedicated
executable. The plugin never needs access to a general-purpose interpreter.

## Controls

Open `/desktop` or choose Desktop alerts from Window Manager. Click a row to
toggle its sound. Sounds start off per channel. Mute all keeps the banners
visible and remembers your sound choices. The deadmans plugin automatically
silences desktop alerts while blocking. These controls do not change phone
sounds. OS permissions, focus modes and sound themes still apply.

- `/desktop test` sends a local test with sound unless muted or blocked.
- `/desktop sound tells` toggles the sound for incoming tells.
- `/desktop mute` and `/desktop unmute` control desktop sounds.
- `/desktop off` and `/desktop on` control the desktop mirror.
- `/pushn toggle` lists the push channels. Use `/pushn toggle tells` to
  change whether both destinations receive incoming tells.

If another profile tool is busy, the plugin holds up to 16 alerts for
15 seconds. Stale alerts expire. Muting a channel or entering Deadman silence
also silences its pending alerts, even if delivery happens after sounds resume.
Each banner title includes the originating profile name when available.
Settings are saved separately per profile.
