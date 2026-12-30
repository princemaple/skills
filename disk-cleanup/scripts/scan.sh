#!/usr/bin/env bash
# Read-only disk usage survey. Never deletes anything. Prints raw sections; the caller (Claude, via
# SKILL.md) ranks, judges safety and presents a list to the user. Sections run a few at a time.
set -uo pipefail
HERE=$(cd -P -- "$(dirname -- "$0")" && pwd)
OUT=$(mktemp -d); trap '/bin/rm -rf -- "$OUT"' EXIT
CODE_ROOTS=(); for r in "$HOME/code" "$HOME/projects" "$HOME/src" "$HOME/dev" "$HOME/playground"; do [ -d "$r" ] && CODE_ROOTS+=("$r"); done
have() { command -v "$1" >/dev/null 2>&1; }
# Real disks only, one mount point each
MOUNTS=$(df -P -x tmpfs -x devtmpfs -x overlay -x efivarfs -x squashfs 2>/dev/null | awk 'NR>1 && $1 ~ /^\// && !s[$1]++ {print $6}' | grep -v '^/boot')

s_overview() {
  df -h -x tmpfs -x devtmpfs -x overlay -x efivarfs -x squashfs 2>/dev/null
  echo "--- inodes ---"; df -i $MOUNTS 2>/dev/null
  echo "--- disk behind each common location (a cleanup only helps the disk it is on) ---"
  have docker && echo "docker root: $(docker info --format '{{.DockerRootDir}}' 2>/dev/null)"
  for l in "$HOME" /tmp /var "$HOME/.cache" "$HOME/.cache/ms-playwright" "$HOME/.npm" "$HOME/.bun" "${CODE_ROOTS[@]}"; do
    [ -e "$l" ] && echo "$l -> $(df -P "$l/" 2>/dev/null | awk 'NR==2{print $6}')"
  done
}
s_top() {
  for m in $MOUNTS; do echo "--- $m ---"; du -xh -t 200M --max-depth=5 "$m" 2>/dev/null | grep -v '/overlay2/' | sort -rh | head -45; done
}
s_procs() {
  for d in /proc/[0-9]*; do
    for k in exe cwd; do l=$(readlink "$d/$k" 2>/dev/null) && [ -n "$l" ] && [ "$l" != / ] && echo "$k $l pid=${d#/proc/}"; done
  done | sort -u -k1,2 | grep -vE ' /(run/containerd|usr/(s?bin|lib|libexec))/'
}
s_deleted() {
  find /proc/[0-9]*/fd -maxdepth 1 -type l -lname '*(deleted)' -printf '%p %l\n' 2>/dev/null | while read -r fd t; do
    b=$(stat -Lc %b "$fd" 2>/dev/null) && [ "$b" -gt 40960 ] && echo "$((b / 2048))M  $fd  $t"
  done | sort -rn | head
}
s_docker() {
  have docker || { echo "docker not installed"; return; }
  docker system df 2>/dev/null
  echo "--- per image, container and volume (LINKS 0 = no container; CONTAINERS 0 = unused image) ---"
  docker system df -v 2>/dev/null | sed '/^Build cache usage/,$d'
  echo "--- containers: status, compose folder (MISSING = its project folder is gone), mounts ---"
  docker ps -aq 2>/dev/null | xargs -r docker inspect --format '{{.Name}}|{{.State.Status}}|{{index .Config.Labels "com.docker.compose.project.working_dir"}}|{{range .Mounts}}{{if .Name}}{{.Name}}{{else}}{{.Source}}{{end}} {{end}}' 2>/dev/null |
    while IFS='|' read -r n s w m; do g=""; [ -n "$w" ] && [ ! -d "$w" ] && g=" MISSING"; echo "$n | $s | ${w:--}$g | $m"; done
}
s_versions() {
  for d in "$HOME"/.local/share/*/versions; do [ -d "$d" ] && du -sh "$d"/* 2>/dev/null; done
  echo "--- nvm: default $(cat "$HOME/.nvm/alias/default" 2>/dev/null), active $(have node && node --version) ---"
  du -sh "$HOME"/.nvm/versions/node/*/ 2>/dev/null
  echo "--- asdf / mise / pyenv / rbenv / rustup / sdkman ---"
  du -sh "$HOME"/.asdf/installs/*/*/ "$HOME"/.local/share/mise/installs/*/*/ "$HOME"/.pyenv/versions/*/ "$HOME"/.rbenv/versions/*/ "$HOME"/.rustup/toolchains/*/ "$HOME"/.sdkman/candidates/*/*/ 2>/dev/null
  echo "--- versions that projects ask for ---"
  find "$HOME" -maxdepth 4 \( -name node_modules -o -name plugins -o -name plugin-index \) -prune -o \( -name .tool-versions -o -name .nvmrc -o -name .node-version \) -print 2>/dev/null |
    while read -r f; do echo "$f: $(tr '\n' ';' <"$f")"; done
}
s_caches() {
  local list=() c
  for c in "$HOME"/.cache/* "$HOME"/.npm/_cacache "$HOME"/.npm/_npx "$HOME"/.bun/install/cache "$HOME"/.local/share/pnpm/store \
    "$HOME"/.yarn "$HOME"/.cargo/registry "$HOME"/.cargo/git "$HOME"/go/pkg/mod "$HOME"/.gradle/caches "$HOME"/.m2/repository \
    "$HOME"/.hex "$HOME"/.nuget "$HOME"/.composer/cache "$HOME"/.docker/buildx /var/cache/apt; do
    [ -e "$c" ] && [ "$(du -xsm "$c/" 2>/dev/null | cut -f1)" -ge 20 ] 2>/dev/null && list+=("$c")
  done
  [ ${#list[@]} -gt 0 ] && "$HERE/freed.sh" "${list[@]}" | sort -t= -k2 -rn
  echo "--- global packages ---"
  du -sh "$HOME"/.bun/install/global "$HOME"/.nvm/versions/node/*/lib/node_modules "$HOME"/.local/share/pnpm/global 2>/dev/null
}
s_tmp() {
  # Claude scratch folders sit two levels deeper, so list each session on its own
  { find /tmp /var/tmp -mindepth 1 -maxdepth 1 -not -name 'claude-*' -print0
    find /tmp/claude-*/s /tmp/claude-*/-* -mindepth 1 -maxdepth 1 -type d -print0; } 2>/dev/null |
    xargs -0 -r du -xsm 2>/dev/null | awk -F'\t' '$1>=20{print $2}' | while read -r d; do
      # ctime, because unpacked files keep an old mtime
      echo "$("$HERE/freed.sh" "$d")  last change $(find "$d" -xdev -printf '%C+\n' 2>/dev/null | sort | tail -1 | cut -c1-16)"
    done | sort -t= -k2 -rn
}
s_tmpgit() {
  find /tmp /var/tmp -xdev -maxdepth 8 -name node_modules -prune -o -name .git -print 2>/dev/null | while read -r g; do
    r=${g%/.git}
    a=$(git -C "$r" status --porcelain 2>/dev/null | wc -l); b=$(git -C "$r" log --oneline HEAD --branches --not --remotes 2>/dev/null | wc -l); c=$(git -C "$r" stash list 2>/dev/null | wc -l)
    [ "$a$b$c" = 000 ] && echo "clean  $r" || echo "UNSAVED uncommitted=$a unpushed=$b stashes=$c  $r"
  done
}
s_projects() {
  [ ${#CODE_ROOTS[@]} -gt 0 ] || { echo "no code folder found"; return; }
  local nm=() d
  while IFS= read -r d; do nm+=("$d"); done < <(find "${CODE_ROOTS[@]}" -maxdepth 4 -type d -name node_modules -prune 2>/dev/null)
  if [ ${#nm[@]} -gt 0 ]; then
    echo "--- node_modules ---"; "$HERE/freed.sh" "${nm[@]}"
    [ -d "$HOME/.bun/install/cache" ] && echo "with bun's cache as well: $("$HERE/freed.sh" "${nm[@]}" "$HOME/.bun/install/cache" | tail -1)"
  fi
  echo "--- build output and virtualenvs over 50M ---"
  find "${CODE_ROOTS[@]}" -maxdepth 4 -type d \( -name node_modules -o -name .git \) -prune -o -type d \( -name _build -o -name deps -o -name target -o -name .angular -o -name .next -o -name .nx -o -name .turbo -o -name dist -o -name .venv -o -name venv \) -prune -print0 2>/dev/null |
    xargs -0 -r du -xsm 2>/dev/null | awk '$1>=50' | sort -rn
  echo "--- extra git worktrees ---"
  find "${CODE_ROOTS[@]}" -maxdepth 3 -name .git -type d -prune 2>/dev/null | while read -r g; do git -C "${g%/.git}" worktree list 2>/dev/null | tail -n +2; done
  echo "--- .git folders over 200M ---"
  find "${CODE_ROOTS[@]}" -maxdepth 3 -name .git -type d -prune -print0 2>/dev/null | xargs -0 -r du -xsm 2>/dev/null | awk '$1>=200' | sort -rn
}
s_system() {
  have journalctl && journalctl --disk-usage 2>/dev/null
  echo "--- /var/log, crash dumps, trash ---"
  du -sh /var/log /var/crash /var/lib/systemd/coredump "$HOME/.local/share/Trash" 2>/dev/null
  if have dpkg; then echo "--- kernels (running: $(uname -r)) ---"; dpkg-query -W -f '${db:Status-Abbrev} ${Package} ${Installed-Size}K\n' 'linux-image-[0-9]*' 'linux-modules-[0-9]*' 2>/dev/null | grep '^ii'; fi
  have snap && { echo "--- disabled snaps ---"; snap list --all 2>/dev/null | grep disabled; }
}
s_backups() {
  find $MOUNTS -xdev \( -path '*/node_modules' -o -path '*/docker/overlay2' -o -path /proc -o -path /usr \) -prune -o -type f -size +1M \
    \( -name '*.dump' -o -name '*.sql' -o -name '*.sql.gz' -o -name '*.bak' -o -name '*.tar' -o -name '*.tar.gz' -o -name '*.tgz' -o -name '*.zip' -o -name '*.zst' \) -printf '%b %TY-%Tm-%Td %h\n' 2>/dev/null |
    awk '{d=$2; b=$1; $1=$2=""; k=substr($0,3); s[k]+=b; n[k]++; if(!(k in o)||d<o[k])o[k]=d; if(d>w[k])w[k]=d} END{for(k in s) if(s[k]>40960) printf "%.0fM  %d files  %s..%s  %s\n", s[k]/2048, n[k], o[k], w[k], k}' | sort -rn | head -15
}
s_large() {
  find $MOUNTS -xdev \( -path '*/docker/overlay2' -o -path /proc -o -path /swapfile -o -name 'swap*.img' \) -prune -o -type f -size +200M -printf '%s %p\n' 2>/dev/null |
    sort -rn | awk '{s=$1; $1=""; printf "%.0fM %s\n", s/1048576, $0}'
}

SECTIONS=(
  "overview|DISK OVERVIEW" "top|LARGEST FOLDERS PER DISK" "procs|RUNNING PROCESS PATHS (in use, never suggest)"
  "deleted|DELETED FILES STILL HELD OPEN (freed only when the process restarts)" "docker|DOCKER"
  "versions|INSTALLED VERSIONS" "caches|CACHES" "tmp|TEMPORARY FOLDERS OVER 20M"
  "tmpgit|GIT CLONES IN TEMPORARY FOLDERS" "projects|PROJECTS" "system|LOGS, KERNELS, SNAPS"
  "backups|BACKUPS AND ARCHIVES BY FOLDER (user data, never a default)" "large|SINGLE FILES OVER 200M"
)
for s in "${SECTIONS[@]}"; do
  while [ "$(jobs -rp | wc -l)" -ge 4 ]; do wait -n; done
  k=${s%%|*}; { b=$SECONDS; "s_$k" >"$OUT/$k" 2>&1; echo "(took $((SECONDS - b))s)" >>"$OUT/$k"; } &
done
wait
for s in "${SECTIONS[@]}"; do printf '\n=== %s ===\n' "${s#*|}"; cat "$OUT/${s%%|*}"; done
