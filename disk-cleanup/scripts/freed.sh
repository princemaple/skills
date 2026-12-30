#!/usr/bin/env bash
# Read-only. Prints what deleting each path would really free, then the total for all of them together.
# `du` counts a hard-linked file even when another link outside the path keeps its data alive (bun and
# pnpm link node_modules into their cache), so here a file counts only if every link is inside the set.
# Usage: freed.sh <path>...
set -uo pipefail
calc() {
  find "$@" -xdev -type f -printf '%D:%i %n %b\n' 2>/dev/null |
    awk '{c[$1]++; n[$1]=$2; b[$1]=$3} END{for(i in c) if(c[i]>=n[i]) s+=b[i]; printf "%.0f", s*512/1048576}'
}
[ $# -gt 0 ] || { echo "usage: freed.sh <path>..." >&2; exit 2; }
for f in "$@"; do
  r=$(readlink -f -- "$f") || continue
  [ -e "$r" ] && echo "frees=$(calc "$r")M  du=$(du -xsm "$r" 2>/dev/null | cut -f1)M  $f"
done
if [ $# -gt 1 ]; then
  all=(); for f in "$@"; do r=$(readlink -f -- "$f") && [ -e "$r" ] && all+=("$r"); done
  [ ${#all[@]} -gt 0 ] && echo "frees=$(calc "${all[@]}")M  ALL TOGETHER"
fi
exit 0
