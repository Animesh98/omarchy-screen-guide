#!/bin/bash
# Prints a file, or a folder's file list and text files, for Claude to read:
# only what the user asked for, at most about 120 KB, never anything that looks
# like a secret. Exits 2 if the path is missing or not allowed.

path=${1/#\~/$HOME}
path=$(realpath -e -- "$path" 2>/dev/null) || { echo "Not found: $1"; exit 2; }

secret='(^|/)(\.ssh|\.gnupg|\.password-store|\.aws|\.kube|\.docker|keyrings|\.mozilla|google-chrome|chromium|BraveSoftware)(/|$)|(^|/)(\.env[^/]*|\.netrc|\.npmrc|\.pypirc|\.git-credentials|id_[a-z0-9_]+|[^/]*\.(pem|key|p12|pfx|kdbx|gpg|asc)|[^/]*(secret|credential|token|password|passwd)[^/]*)$'
if [[ $path =~ $secret || $path == /etc/shadow* || $path == /proc/* || $path == /sys/* || $path == / || $path == "$HOME" ]]; then
  echo "Not shared: $1 looks private."
  exit 2
fi

left=122880
show() {
  local file=$1 size
  [[ ${file#"$path"/} =~ $secret ]] && return
  grep -Iq . "$file" 2>/dev/null || return
  size=$(stat -c %s "$file")
  (( left > 200 )) || return
  echo "=== ${file/#$HOME/\~} ==="
  head -c $(( size < 40960 && size < left ? size : (left < 40960 ? left : 40960) )) "$file"
  (( size > 40960 || size > left )) && echo "… (cut short)"
  echo
  left=$(( left - (size < 40960 ? size : 40960) ))
}

if [[ -f $path ]]; then show "$path"; exit 0; fi
echo "Folder ${path/#$HOME/\~}:"
mapfile -t files < <(find "$path" -maxdepth 4 \( -name .git -o -name node_modules -o -name build -o -name dist -o -name .cache -o -name __pycache__ -o -name target \) -prune -o -type f -print 2>/dev/null | sort | head -200)
for f in "${files[@]}"; do printf '%s  %s bytes\n' "${f#"$path"/}" "$(stat -c %s "$f")"; done
echo
# Read first what explains the project, then the rest.
for f in "${files[@]}"; do [[ ${f##*/} =~ ^(README|readme|manifest|package|Cargo|pyproject|CMakeLists) ]] && show "$f"; done
# Then the source, and last whatever is long and generated.
late='\.(xml|lock|svg|min\.js|map|csv)$|-lock\.json$'
for f in "${files[@]}"; do [[ ${f##*/} =~ ^(README|readme|manifest|package|Cargo|pyproject|CMakeLists) || $f =~ $late ]] || show "$f"; done
for f in "${files[@]}"; do [[ $f =~ $late ]] && show "$f"; done
exit 0
