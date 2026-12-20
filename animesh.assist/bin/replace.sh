#!/bin/bash
# Pastes stdin over the selection in the window with address $1. The text stays
# on the clipboard. Exits 3, with nothing pasted, if that window can't be focused.

wl-copy || exit 1
[[ $1 =~ ^0x[0-9a-f]+$ ]] || exit 3

active() { [[ $(hyprctl activewindow -j 2>/dev/null | jq -r '.address // ""') == "$1" ]]; }

# Closing the panel gives focus to whatever is under the mouse, which may be
# another window, so ask for the right one.
sleep .15
active "$1" || hyprctl dispatch "hl.dsp.focus({ window = \"address:$1\" })" >/dev/null 2>&1
sleep .05
active "$1" || exit 3

hyprctl dispatch 'o.universal_paste' >/dev/null 2>&1
