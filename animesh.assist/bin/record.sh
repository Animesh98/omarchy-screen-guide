#!/bin/bash
# Keeps a record of one guide session, for looking back at later.
#
#   record.sh           prints the session's folder, or "off", then appends the
#                       JSON lines on stdin to its log.jsonl until stdin closes
#
# Each session is a folder in ~/.local/share/omarchy-assist/sessions with its
# log (compressed with zstd once the session ends) and the screenshots Claude
# was shown. index.jsonl has a line per session. Oldest sessions go first to
# keep all of it under ASSIST_HISTORY_MB (500) and ASSIST_HISTORY_DAYS (90);
# nothing is kept while the disk has less than 2 GB free.

root=${XDG_DATA_HOME:-$HOME/.local/share}/omarchy-assist/sessions
cap_mb=${ASSIST_HISTORY_MB:-500}
days=${ASSIST_HISTORY_DAYS:-90}
log_cap=$((8 * 1024 * 1024))
umask 077

prune() {
  find "$root" -mindepth 1 -maxdepth 1 -type d -mtime +"$days" -exec rm -rf {} + 2>/dev/null
  local total
  total=$(du -sm "$root" 2>/dev/null | cut -f1)
  if (( ${total:-0} > cap_mb )); then
    # Oldest first, down to 90%, leaving the one being written.
    while read -r old; do
      [[ $old == "${1:-}" ]] && continue
      rm -rf "$old"
      total=$(du -sm "$root" | cut -f1)
      (( total <= cap_mb * 9 / 10 )) && break
    done < <(find "$root" -mindepth 1 -maxdepth 1 -type d | sort)
  fi
  # The index only lists sessions that are still there.
  if [[ -f $root/index.jsonl ]]; then
    local kept=$root/.index.$$
    while IFS= read -r line; do
      name=$(jq -r '.session // ""' <<<"$line" 2>/dev/null)
      [[ -n $name && -d $root/$name ]] && printf '%s\n' "$line"
    done < "$root/index.jsonl" > "$kept"
    mv "$kept" "$root/index.jsonl"
  fi
}

mkdir -p "$root" || { echo off; cat >/dev/null; exit 0; }
free=$(df -Pm "$root" | awk 'NR == 2 { print $4 }')
if (( ${free:-0} < 2048 )); then echo off; cat >/dev/null; exit 0; fi

name=$(date +%Y-%m-%d_%H%M%S)
dir=$root/$name
mkdir -p "$dir" || { echo off; cat >/dev/null; exit 0; }
echo "$dir"
prune "$dir" &

# A runaway session stops being written at the cap, and the rest is let go.
{ head -c "$log_cap"; cat >/dev/null; } >> "$dir/log.jsonl"

wait
last=$(tail -n 1 "$dir/log.jsonl" 2>/dev/null)
[[ $(jq -r '.kind // ""' <<<"$last" 2>/dev/null) == end ]] || last='{"kind":"end","why":"cut off"}'
jq -c --arg session "$name" --argjson images "$(find "$dir" -name '*.jpg' | wc -l)" \
  '{ session: $session, images: $images } + del(.kind)' <<<"$last" >> "$root/index.jsonl" 2>/dev/null
zstd -q --rm -f "$dir/log.jsonl" 2>/dev/null
prune "$dir"
exit 0
