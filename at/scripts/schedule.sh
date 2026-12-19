#!/usr/bin/env bash
# Queue, list and cancel one-off jobs in the local `at` queue.
set -euo pipefail

tz=${AT_TZ:-Asia/Shanghai}
jobs_root=${AT_JOBS_DIR:-$HOME/.local/state/at-jobs}
skill_scripts=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

die() {
  echo "error: $*" >&2
  exit 1
}

usage() {
  cat <<'EOF'
schedule.sh when <time>
schedule.sh add --when <time> [--name N] [--cwd DIR] (--shell CMD | --prompt-file FILE | --deploy TARGET...)
schedule.sh list | history | show <job-no|dir> | cancel <job-no>

<time>: 9pm | 21:30 | tomorrow 9am | 2026-12-03 14:00 | in 30m | +2h
Times are read in $AT_TZ (default Asia/Shanghai).
EOF
}

# Prints the epoch for a time expression. Only known shapes are accepted, because GNU date
# silently reads unexpected input (e.g. "30m" is a military time zone).
resolve() {
  local raw day='' time='' epoch now
  raw=$(tr '[:upper:]' '[:lower:]' <<<"$1" | sed -E 's/^ *(at )?//; s/ +/ /g; s/ *$//')
  raw=$(sed -E 's/([0-9]) (am|pm)\b/\1\2/' <<<"$raw")
  now=$(date +%s)

  if [[ $raw =~ ^(in\ |\+)\ ?([0-9]+)\ ?(m|min|mins|minute|minutes|h|hr|hrs|hour|hours|d|day|days)$ ]]; then
    local n=${BASH_REMATCH[2]} unit
    case ${BASH_REMATCH[3]} in
      m*) unit=60 ;;
      h*) unit=3600 ;;
      d*) unit=86400 ;;
    esac
    epoch=$((now + 10#$n * unit))
  else
    local day_re='(today|tomorrow|[0-9]{4}-[0-9]{2}-[0-9]{2})'
    local time_re='([0-9]{1,2}(:[0-9]{2})?(am|pm)|[0-9]{1,2}:[0-9]{2})'
    if [[ $raw =~ ^$time_re$ ]]; then
      time=$raw
    elif [[ $raw =~ ^$day_re\ $time_re$ ]]; then
      day=${raw%% *} time=${raw#* }
    elif [[ $raw =~ ^$time_re\ $day_re$ ]]; then
      time=${raw%% *} day=${raw#* }
    else
      die "unrecognised time '$1' (use e.g. 9pm, 21:30, tomorrow 9am, 2026-12-03 14:00, in 30m)"
    fi
    epoch=$(TZ=$tz date -d "${day:-today} $time" +%s) || die "invalid time '$1'"
    # a bare clock time that has passed means the next occurrence
    if [[ -z $day ]] && ((epoch <= now)); then
      epoch=$(TZ=$tz date -d "tomorrow $time" +%s)
    fi
  fi

  # `at` has minute resolution and runs past times immediately
  epoch=$(((epoch + 59) / 60 * 60))
  ((epoch > now)) || die "'$1' is in the past"
  echo "$epoch"
}

describe() {
  echo "$(TZ=$tz date -d "@$1" '+%a %Y-%m-%d %H:%M') $tz ($(date -u -d "@$1" '+%a %H:%M') UTC)"
}

job_dir_of() {
  at -c "$1" 2>/dev/null | grep -oE "$jobs_root/[^ '\\]+/job\.sh" | tail -1 | xargs -r dirname || true
}

add() {
  local when='' name='' cwd=$PWD kind='' shell_cmd='' prompt_file=''
  local -a targets=()

  while (($#)); do
    case $1 in
      --when) when=$2 && shift 2 ;;
      --name) name=$2 && shift 2 ;;
      --cwd) cwd=$2 && shift 2 ;;
      --shell) kind+=shell shell_cmd=$2 && shift 2 ;;
      --prompt-file) kind+=prompt prompt_file=$2 && shift 2 ;;
      --deploy) kind+=deploy && shift && targets=("$@") && break ;;
      *) die "unknown option $1" ;;
    esac
  done

  [[ -n $when ]] || die "--when is required"
  [[ $kind =~ ^(shell|prompt|deploy)$ ]] || die "give exactly one of --shell, --prompt-file, --deploy"
  [[ -d $cwd ]] || die "no such directory: $cwd"
  [[ $(systemctl is-active atd 2>/dev/null) == active ]] || die "atd is not running"

  local epoch
  epoch=$(resolve "$when")

  case $kind in
    deploy)
      ((${#targets[@]})) || die "--deploy needs at least one target"
      # fails here, not at run time, on a bad target or a broken gh login
      bash "$skill_scripts/deploy.sh" --check "${targets[@]}"
      ;;
    prompt) [[ -s $prompt_file ]] || die "prompt file is missing or empty" ;;
    shell) bash -n -c "$shell_cmd" || die "the command has a syntax error" ;;
  esac

  name=$(tr -c 'a-zA-Z0-9_-' '-' <<<"${name:-$kind}" | sed -E 's/-+/-/g; s/^-|-$//g' | cut -c1-40)
  mkdir -p "$jobs_root"
  local dir
  dir=$(mktemp -d "$jobs_root/$(TZ=$tz date -d "@$epoch" +%Y%m%d-%H%M)-$name-XXXX")

  # Scripts are copied so that later edits to the skill don't change a queued job
  local -a run
  case $kind in
    deploy)
      cp "$skill_scripts/deploy.sh" "$dir/"
      run=(bash "$dir/deploy.sh" "${targets[@]}")
      ;;
    prompt)
      cp "$skill_scripts/run-claude.sh" "$dir/"
      cp "$prompt_file" "$dir/prompt.txt"
      run=(bash "$dir/run-claude.sh" "$dir/prompt.txt")
      ;;
    shell)
      printf '%s\n' "$shell_cmd" >"$dir/command.sh"
      run=(bash -e -o pipefail "$dir/command.sh")
      ;;
  esac

  {
    echo '#!/usr/bin/env bash'
    # optional, user-managed environment for unattended jobs; never copied into the queue
    echo 'if [ -r "$HOME/.config/at-skill/env" ]; then set -a; . "$HOME/.config/at-skill/env"; set +a; fi'
    printf 'stamp() { TZ=%q date "+%%F %%T %%Z"; }\n' "$tz"
    echo 'echo "$(stamp) start"'
    printf 'cd %q && ' "$cwd"
    printf '%q ' "${run[@]}"
    printf '\nstatus=$?\n'
    printf 'echo "$status" > %q\n' "$dir/status"
    echo 'echo "$(stamp) exit $status"'
  } >"$dir/job.sh"

  local out job
  # env -i keeps the session's tokens out of the queued job
  if ! out=$(echo "bash $dir/job.sh >> $dir/log 2>&1" |
    env -i HOME="$HOME" PATH="$PATH:$HOME/.local/bin" TZ=UTC SHELL=/bin/sh \
      at -t "$(date -u -d "@$epoch" +%Y%m%d%H%M)" 2>&1); then
    rm -rf "$dir"
    die "at refused the job: $out"
  fi
  job=$(sed -nE 's/^job ([0-9]+) at .*/\1/p' <<<"$out")
  [[ -n $job ]] || die "could not read the job number from: $out"
  echo "$job" >"$dir/job-no"

  echo "queued job $job: $(describe "$epoch")"
  echo "dir: $dir"
}

list() {
  local found=0 job rest dir
  while read -r job rest; do
    [[ -n $job ]] || continue
    found=1
    dir=$(job_dir_of "$job")
    echo "$job  $rest  ${dir:+$(basename "$dir")}"
  done < <(TZ=$tz atq | sort -k1,1n)
  ((found)) || echo "queue is empty"
}

history_() {
  local dir state
  [[ -d $jobs_root ]] || { echo "no jobs yet" && return; }
  for dir in $(ls -1dt "$jobs_root"/*/ 2>/dev/null | head -15); do
    if [[ -f $dir/cancelled ]]; then
      state=cancelled
    elif [[ -f $dir/status ]]; then
      state="exit $(<"$dir/status")"
    elif [[ -f $dir/log ]]; then
      state='running or interrupted'
    else
      state=pending
    fi
    echo "$state  ${dir%/}"
  done
}

show() {
  local dir=$1
  if [[ $1 =~ ^[0-9]+$ ]]; then
    dir=$(job_dir_of "$1")
    # finished jobs have left the queue; job numbers are never reused by `at`
    [[ -n $dir ]] || dir=$(grep -lx "$1" "$jobs_root"/*/job-no 2>/dev/null | tail -1 | xargs -r dirname || true)
  fi
  [[ -d $dir ]] || die "no such job: $1"
  echo "dir: $dir"
  local f
  for f in command.sh prompt.txt job.sh log status; do
    [[ -f $dir/$f ]] || continue
    echo "--- $f"
    tail -n 60 "$dir/$f"
  done
}

cancel() {
  [[ $1 =~ ^[0-9]+$ ]] || die "cancel takes a job number"
  local dir
  dir=$(job_dir_of "$1")
  atrm "$1"
  [[ -n $dir ]] && touch "$dir/cancelled"
  echo "cancelled job $1 ${dir:+($(basename "$dir"))}"
}

command=${1:-}
(($#)) && shift
case $command in
  when)
    epoch=$(resolve "$*")
    describe "$epoch"
    ;;
  add) add "$@" ;;
  list) list ;;
  history) history_ ;;
  show) show "${1:?job number or directory}" ;;
  cancel) cancel "${1:?job number}" ;;
  *) usage && exit 1 ;;
esac
