#!/bin/bash
# Reads Hyprland's monitors and clients as JSON and prints a "x,y wxh" line for
# every window on show.
jq -rs '
  (.[0] | map(.activeWorkspace.name, .specialWorkspace.name) | map(select(. != null and . != ""))) as $shown
  | .[1][]
  | select(.mapped and (.hidden | not) and (.workspace.name as $name | $shown | index($name) != null))
  | "\(.at[0]),\(.at[1]) \(.size[0])x\(.size[1])"' 2>/dev/null
