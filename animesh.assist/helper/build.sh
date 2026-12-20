#!/bin/bash
# Builds bin/helper from this folder. Needs gcc and wayland-scanner, which
# Omarchy has. Run it again after changing helper.c.
set -e
cd "$(dirname "$0")"
out=$(mktemp -d); trap 'rm -rf -- "$out"' EXIT
for p in screencopy virtual-pointer; do
  wayland-scanner client-header "$p.xml" "$out/$p.h"
  wayland-scanner private-code "$p.xml" "$out/$p.c"
done
gcc -O2 -Wall -Wno-unused-parameter -I"$out" helper.c "$out"/*.c -o ../bin/helper -lwayland-client -lm
