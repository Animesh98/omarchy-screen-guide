#!/bin/bash
# Carries out one step of the guide with the real pointer and keyboard.
#
#   act.sh SCREEN EXPECTED WINDOW ACTION ...
#     click|double|right X Y      scroll X Y up|down      drag X Y X2 Y2
#     type X Y [enter]            the text comes on stdin; X Y may be "- -"
#     key KEY [MODIFIER...]      switch ADDRESS
#
# EXPECTED is where the last step left the pointer ("x y", or "" for the first).
# Exits 4 if the user has moved it well away since (a bump doesn't count),
# because then they have taken over, and 5 if WINDOW can't be focused. Prints where the pointer ends up.

helper="${0%/*}/helper"
screen=$1 expected=$2 window=$3 action=$4
shift 4

# The shortcut that started this may still be held down, and Super with a click
# moves the window instead. Wait for the keys to come up.
for _ in {1..60}; do
  [[ $(hyprctl eval 'for _, k in ipairs({ "Super_L", "Super_R", "Control_L", "Control_R", "Alt_L", "Shift_L", "Shift_R" }) do if hl.is_key_down(k) then error("held") end end' 2>/dev/null) == *held* ]] || break
  sleep .04
done

position() { hyprctl cursorpos 2>/dev/null | tr -d ','; }

if [[ -n $expected ]]; then
  read -r ex ey <<<"$expected"
  read -r x y <<<"$(position)"
  (( (x - ex) ** 2 + (y - ey) ** 2 <= 6400 )) || exit 4
fi

# Keys go to the window in front, so make sure it is still the same one.
focus() {
  [[ $window =~ ^0x[0-9a-f]+$ ]] || return 0
  active() { [[ $(hyprctl activewindow -j 2>/dev/null | jq -r '.address // ""') == "$window" ]]; }
  active && return 0
  hyprctl dispatch "hl.dsp.focus({ window = \"address:$window\" })" >/dev/null 2>&1
  sleep .08
  active || exit 5
}

# Begins watching for the reaction before causing it.
watching=""
expect() {
  exec 8< <("$helper" settle "$screen" 2>/dev/null)
  watching=1
  read -r -t 1 -u 8 _
}

case $action in
  click | double | right)
    "$helper" move "$1" "$2" || exit
    sleep .06
    expect
    "$helper" "$action" || exit
    ;;
  scroll)
    if [[ $1 != - ]]; then
      "$helper" move "$1" "$2" || exit
    else
      # The wheel goes to whatever is under the pointer. Right after a click on
      # the guide's own buttons that is the guide, so go to the window first.
      read -r x y <<<"$(position)"
      spot=$(hyprctl --batch -j "clients ; layers" | jq -rs --arg w "$window" --argjson x "${x:-0}" --argjson y "${y:-0}" '
        (.[0][] | select(.address == $w)) as $c
        | def within(l; t; w; h): $x >= l and $x < l + w and $y >= t and $y < t + h;
        if within($c.at[0]; $c.at[1]; $c.size[0]; $c.size[1])
          and ([.[1][].levels[][] | select(.namespace == "omarchy-assist") | select(within(.x; .y; .w; .h))] | length == 0)
        then empty else "\($c.at[0] + $c.size[0] / 2 | floor) \($c.at[1] + $c.size[1] / 2 | floor)" end')
      if [[ $spot ]]; then "$helper" move $spot || exit; fi
    fi
    expect
    "$helper" scroll "$3" || exit
    ;;
  switch)
    [[ $1 =~ ^0x[0-9a-f]+$ ]] || exit 1
    # Another workspace slides in: wait until it is all there.
    expect
    hyprctl dispatch "hl.dsp.focus({ window = \"address:$1\" })" >/dev/null 2>&1
    ;;
  drag)
    "$helper" drag "$1" "$2" "$3" "$4" || exit
    sleep .3
    ;;
  type)
    if [[ $1 != - ]]; then
      "$helper" move "$1" "$2" || exit
      "$helper" click || exit
      sleep .15
    else
      focus
    fi
    text=$(cat; echo .); text=${text%.}
    if [[ $text == *$'\n'* ]]; then
      # Several lines are pasted: typing a line break is pressing Return, which
      # would send a chat message halfway. The clipboard is put back after.
      old=$(wl-paste -n -t text/plain 2>/dev/null; echo .); had=$?
      printf '%s' "$text" | wl-copy || exit 1
      hyprctl dispatch 'o.universal_paste' >/dev/null 2>&1
      sleep .4
      if [[ $had == 0 && $old != . ]]; then printf '%s' "${old%.}" | wl-copy; fi
    elif [[ $3 == enter ]]; then
      printf '%s' "$text" | wtype -d 3 - || exit 1
      # Let suggestions catch up with the typing before it is entered.
      sleep .25
      expect
      wtype -k Return || exit 1
    else
      printf '%s' "$text" | wtype -d 3 - || exit 1
      sleep .3
    fi
    ;;
  key)
    key=$1
    shift
    expect
    if [[ $1 == super ]]; then
      if [[ $key == space ]]; then omarchy-menu summon root
      else hyprctl dispatch "hl.dsp.focus({ workspace = \"$key\" })" >/dev/null; fi
    else
      focus
      press=()
      for mod in "$@"; do press+=(-M "$mod"); done
      press+=(-k "$key")
      for mod in "$@"; do press+=(-m "$mod"); done
      wtype "${press[@]}" || exit 1
    fi
    ;;
  *) exit 1 ;;
esac

# Wait for the app to react and the screen to come to rest.
[[ -n $watching ]] && cat <&8 >/dev/null
position
