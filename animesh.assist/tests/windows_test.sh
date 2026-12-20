#!/bin/bash
# Hidden special workspaces have no id, and once passed for the visible one.
cd "$(dirname "$0")/.." || exit 1
clients='[{"mapped":true,"hidden":false,"at":[8,34],"size":[1256,670],"workspace":{"name":"4","id":4}},
 {"mapped":true,"hidden":false,"at":[12,38],"size":[10,10],"workspace":{"name":"2","id":2}},
 {"mapped":true,"hidden":false,"at":[293,26],"size":[694,347],"workspace":{"name":"special:qconsole"}}]'
check() { [[ $(printf '%s\n%s' "$1" "$clients" | bin/windows.sh) == "$2" ]] || { echo "failed: $1"; exit 1; }; }
check '[{"activeWorkspace":{"name":"4","id":4},"specialWorkspace":{"name":""}}]' "8,34 1256x670"
check '[{"activeWorkspace":{"name":"4","id":4},"specialWorkspace":{"name":"special:qconsole"}}]' $'8,34 1256x670\n293,26 694x347'
echo "window tests passed"
