#!/bin/bash
# Lets the user drag over an area, or click a window, and prints it as
# "x y w h", the image type, and the image in base64. The image is never saved.
# Exits 1 if the user cancels and 2 if the screen can't be read.

cleanup() { [[ -n $freeze ]] && kill "$freeze" 2>/dev/null; }
trap cleanup EXIT

# The windows on show, which a click can pick. Workspaces are matched
# by name, because special ones have no id.
windows=$(hyprctl -j --batch "monitors ; clients" 2>/dev/null | "${0%/*}/windows.sh")

# Freeze the screen, as Omarchy's own text capture does, so it can't move
# between choosing the area and reading it.
hyprpicker -r -z >/dev/null 2>&1 &
freeze=$!
sleep .1

# Outline the choice in the theme's accent color.
accent=$(sed -nE 's/^accent *= *"?(#[0-9a-fA-F]{6}).*/\1/p' ~/.local/state/omarchy/current/theme/colors.toml 2>/dev/null | head -1)
accent=${accent:-#ffffff}

# With no windows this must be given nothing at all: a blank line makes it quit.
area=$(slurp -o -b '#00000080' -c "${accent}ff" -B '#00000000' -s '#00000000' -w 2 -f '%x %y %w %h' < <(printf '%s' "$windows") 2>/dev/null)
[[ -n $area ]] || exit 1
read -r x y w h <<<"$area"

# Claude takes images up to 5 MB once encoded, so a large one goes as JPEG.
mime=image/png
image=$(timeout 5 grim -g "$x,$y ${w}x$h" - | base64 -w0)
if (( ${#image} > 4500000 )); then
  mime=image/jpeg
  image=$(timeout 5 grim -t jpeg -q 85 -g "$x,$y ${w}x$h" - | base64 -w0)
fi
[[ -n $image ]] || exit 2

printf '%s\n%s\n%s\n' "$area" "$mime" "$image"
