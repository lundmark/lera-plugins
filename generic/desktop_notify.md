# Desktop alerts

Load this optional plugin alongside `push_notify`. It mirrors accepted
Pushover requests on this computer using Lera's built-in native desktop
notifications on Linux, Windows, and macOS. Disconnect notifications are
mirrored too. The same push channel toggles, grace period, and rate limits
apply; rejected push requests are not mirrored. A network delivery failure
after a push request is accepted does not cancel its local notification.
Alerts may appear on the lock screen.

## Setup

Use a Lera build that provides the native `notify` API and load this plugin
after `push_notify`:

```lua
assert(plugin.load("push_notify"))
assert(plugin.load("desktop_notify"))
```

No separate program or profile registration is needed. The operating system
may ask Lera for notification permission the first time.

## Controls

Open `/desktop` or choose Desktop alerts from Window Manager. Click a row to
toggle its sound. Sounds start off per channel. Mute all keeps banners visible
and remembers the channel sound choices. The `deadmans` plugin automatically
silences desktop alert sounds while it is active. These controls do not change
phone sounds. Operating-system permissions, focus modes, and sound themes
still apply.

- `/desktop test` sends a local test with sound unless muted or Deadman is
  active.
- `/desktop sound tells` toggles sound for incoming tells.
- `/desktop mute` and `/desktop unmute` control all desktop sounds.
- `/desktop off` and `/desktop on` control the desktop mirror.
- `/pushn toggle` lists the push channels. Use `/pushn toggle tells` to change
  whether accepted incoming tells go to either destination.

Each banner title includes the originating session profile name when
available. Settings are saved separately per profile.

Lera queues notifications on its host-owned background worker, so submission
does not block Lua or the event loop. The native queue holds 32 notifications
across sessions. Its enabled setting and queue are process-wide; the popup
reports when the native backend is unavailable, disabled in Lera, or rejects a
submission. Queue acceptance is not an operating-system delivery receipt, and
notifications still queued during shutdown may be discarded.

The profile's `init.lua`, not this plugin, controls Lera's process-wide
notification setting with `notify.enabled(true|false)`.
