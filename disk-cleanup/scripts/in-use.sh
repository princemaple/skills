#!/usr/bin/env bash
# Read-only. Says whether anything uses a path: a process (cwd, exe, open file, command line) or a
# container mount, running or stopped. Exit 1 if any path is in use, so a delete can be chained on it.
# Usage: in-use.sh <path>...
set -uo pipefail
[ $# -gt 0 ] || { echo "usage: in-use.sh <path>..." >&2; exit 2; }
refs=$(
  for d in /proc/[0-9]*; do
    p=${d#/proc/}
    cmd=$(tr '\0' ' ' 2>/dev/null <"$d/cmdline") || continue
    find "$d/cwd" "$d/exe" "$d/fd" -maxdepth 1 -type l -printf "path\tpid=$p ${cmd:0:50}\t%l\n" 2>/dev/null
    # this script and the shell calling it name the paths too
    case "$cmd" in *in-use.sh*) ;; *) printf 'cmd\tpid=%s\t%s\n' "$p" "$cmd" ;; esac
  done
  command -v docker >/dev/null 2>&1 && docker ps -aq 2>/dev/null | xargs -r docker inspect --format \
    '{{$n := .Name}}{{$s := .State.Status}}{{range .Mounts}}{{printf "path\tcontainer=%s (%s)\t%s\n" $n $s .Source}}{{end}}' 2>/dev/null
)
rc=0
for f in "$@"; do
  r=$(readlink -f -- "$f")
  hit=$(T="$r" F="$f" awk -F'\t' 'BEGIN{t=ENVIRON["T"]; f=ENVIRON["F"]}
    $1=="path" && ($3==t || index($3, t "/")==1) {print "   " $2 " -> " $3}
    $1=="cmd" && (index($3,t) || index($3,f)) {print "   " $2 " command: " substr($3,1,120)}' <<<"$refs" | sort -u | head -5)
  if [ -n "$hit" ]; then echo "IN USE  $f"; echo "$hit"; rc=1; else echo "free    $f"; fi
done
exit $rc
