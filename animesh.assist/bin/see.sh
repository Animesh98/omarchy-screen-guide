#!/bin/bash
# Prints the window in front as JSON, then screen $1 as a small JPEG in base64.
# $2 is its width: at most 1280 pixels are sent, which is enough to read and
# to point precisely, and costs about 1,200 tokens. Never saved to disk.

# The other windows too, so that Claude can switch to one.
hyprctl --batch -j "activewindow ; clients" 2>/dev/null | jq -cs '.[0] as $a | ($a | {
  title, class, address, terminal: ([.tags[]? | rtrimstr("*")] | index("terminal") != null)
}) + { windows: [.[1][] | select(.mapped and (.workspace.name | startswith("special") | not))
  | { address, title, class, workspace: .workspace.name }] }' 2>/dev/null || echo '{}'
[[ -n $1 && $2 =~ ^[0-9]+$ ]] || exit 1
scale=$(awk -v w="$2" 'BEGIN { printf "%.4f", (w > 1280 ? 1280 / w : 1) }')
# $3, if given, is where the picture is kept for the session's record.
if [[ -n $3 && -d ${3%/*} ]]; then
  timeout 5 grim -o "$1" -s "$scale" -t jpeg -q 82 - | tee "$3" | base64 -w0
else
  timeout 5 grim -o "$1" -s "$scale" -t jpeg -q 82 - | base64 -w0
fi
echo
