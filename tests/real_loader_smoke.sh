#!/bin/sh
set -eu

script_dir=$(CDPATH= cd "$(dirname "$0")/.." && pwd -P)
plugins_root=${PLUGIN_ROOT:-$script_dir}
lera_root=${LERA_ROOT:-}
if [ -z "$lera_root" ] || [ ! -x "$lera_root/build/lera" ]; then
  printf '%s\n' "SKIP real loader smoke: set LERA_ROOT to a built Lera checkout"
  exit 0
fi

tmp=$(mktemp -d "${TMPDIR:-/tmp}/lera-plugin-smoke.XXXXXX")
trap 'rm -rf "$tmp"' EXIT HUP INT TERM
profile=$tmp/profile
mkdir -p "$profile" "$tmp/home" "$tmp/config"
printf '%s\n' 'gui_renderer = software' >"$profile/profile.conf"

cat >"$profile/init.lua" <<'LUA'
local root = assert(os.getenv("LERA_PLUGINS_ROOT"))
assert(plugin.add_path(root .. "/generic"))
assert(plugin.add_path(root .. "/3scapes"))
local starter = require("distribution").setup({ preset = "3scapes" })
local expected = {
  "autologin", "deadmans", "gmcp_state", "help", "input_echo", "mxp_links", "push_notify",
  "chat_monitor", "roominfo", "mapper", "mapview", "minimap", "speedwalk", "autostepper",
  "player_stats", "mercenary", "kill_trigger", "stats_window", "mudstatus",
}
for _, name in ipairs(expected) do
  assert(starter.plugins[name], "preset did not return plugin " .. name)
  io.stdout:write("[real-loader] loaded ", name, "\n")
end
io.stdout:flush()
lera.quit()
LUA

output=$tmp/output.log
set +e
HOME=$tmp/home XDG_CONFIG_HOME=$tmp/config LERA_PLUGINS_ROOT=$plugins_root \
  timeout 60 "$lera_root/build/lera" --headless "$profile" >"$output" 2>&1
status=$?
set -e
cat "$output"

if [ "$status" -eq 124 ]; then
  printf '%s\n' "real loader smoke timed out after 60 seconds" >&2
  exit 1
fi
if [ "$status" -ne 0 ]; then
  printf 'real loader smoke exited %d\n' "$status" >&2
  exit 1
fi
if grep -E "failed to load plugin|plugin module is not allowed|stack traceback|Lua error" "$output" >/dev/null; then
  printf '%s\n' "real loader smoke found a plugin load error" >&2
  exit 1
fi
for name in autologin deadmans gmcp_state help input_echo mxp_links push_notify \
  chat_monitor roominfo mapper mapview minimap speedwalk autostepper player_stats \
  mercenary kill_trigger stats_window mudstatus; do
  grep -F "[real-loader] loaded $name" "$output" >/dev/null || {
    printf 'real loader smoke did not observe %s\n' "$name" >&2
    exit 1
  }
done
printf '%s\n' "REAL LOADER SMOKE PASS"
