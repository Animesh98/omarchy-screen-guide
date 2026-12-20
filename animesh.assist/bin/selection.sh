#!/bin/bash
# Prints the text selected in the focused window, as JSON with that window's
# address. Reads it by pressing copy, then puts the clipboard back as it was.

umask 077
dir=$(mktemp -d --tmpdir="${XDG_RUNTIME_DIR:-/tmp}" assist.XXXXXX) || exit 1
trap 'rm -rf -- "$dir"' EXIT

window=$(hyprctl activewindow -j 2>/dev/null)
address=$(jq -r '.address // ""' <<<"$window" 2>/dev/null)
terminal=$(jq -r '[.tags[]? | rtrimstr("*")] | index("terminal") != null' <<<"$window" 2>/dev/null)
[[ $terminal == true ]] || terminal=false
mods=CTRL
[[ $terminal == true ]] && mods="CTRL SHIFT"

types=$(timeout 1 wl-paste --list-types 2>/dev/null)
kept=""
for type in image/png image/jpeg text/uri-list 'text/plain;charset=utf-8' text/plain UTF8_STRING; do
  if grep -qxF "$type" <<<"$types"; then
    timeout 2 wl-paste --no-newline --type "$type" >"$dir/kept" 2>/dev/null && kept=$type
    break
  fi
done
secret=()
grep -qx 'x-kde-passwordManagerHint' <<<"$types" && secret=(--sensitive)

# The same key press Super + C makes; see default/hypr/bindings/clipboard.lua.
press() { hyprctl dispatch "hl.dsp.send_key_state({ mods = \"$mods\", key = \"C\", state = \"$1\" })" >/dev/null 2>&1; }

wl-copy --clear
press down
sleep .05
press up

: >"$dir/text"
for _ in {1..14}; do
  timeout .5 wl-paste --no-newline --type text >"$dir/text" 2>/dev/null && [[ -s $dir/text ]] && break
  sleep .05
done

if [[ -n $kept ]]; then
  wl-copy "${secret[@]}" --type "$kept" <"$dir/kept"
else
  wl-copy --clear
fi

jq -cn --arg address "$address" --argjson terminal "$terminal" --rawfile text "$dir/text" \
  '{address: $address, terminal: $terminal, text: $text}'
