#!/usr/bin/env bash
# Deploy preset for songri-desk: backend first, then frontend projects one by one,
# stopping at the first failure.
#
#   deploy.sh [--check | --dry-run] <backend | frontend-project>...
set -euo pipefail

backend=${DEPLOY_BACKEND_REPO:-princemaple/songri-desk}
frontend=${DEPLOY_FRONTEND_REPO:-princemaple/songri-desk-frontend}
poll=${DEPLOY_POLL_SECONDS:-15}
timeout=${DEPLOY_TIMEOUT_SECONDS:-1800}

log() { echo "$(TZ=Asia/Shanghai date '+%F %T') $*"; }
die() {
  log "error: $*" >&2
  exit 1
}

mode=run
case ${1:-} in
  --check) mode=check && shift ;;
  --dry-run) mode=dry && shift ;;
esac
(($#)) || die "no targets given"

projects=$(gh api "repos/$frontend/contents/.github/workflows/deploy-frontend.yml" \
  -H 'Accept: application/vnd.github.raw' |
  awk '/options:/ {on=1; next} on && /^[[:space:]]*- / {print $2; next} on {on=0}') ||
  die "cannot read the frontend project list (check 'gh auth status')"

want_backend=0
targets=()
for t in "$@"; do
  if [[ $t == backend ]]; then
    want_backend=1
  elif grep -qx -- "$t" <<<"$projects"; then
    [[ " ${targets[*]-} " == *" $t "* ]] || targets+=("$t")
  else
    die "unknown target '$t'; use backend or one of: $(echo $projects)"
  fi
done
((want_backend)) && targets=(backend "${targets[@]}")

if [[ $mode == check ]]; then
  echo "deploy order: ${targets[*]}"
  exit 0
fi

# ---- dry run: what would ship ----

commits_since() {
  gh api "repos/$1/compare/$2...main" \
    --jq '.commits | reverse | .[] | "    " + .sha[0:8] + " " + (.commit.message | split("\n")[0])'
}

# Filtered here: `gh run list --status success` can leave out recent runs
successful_runs() {
  gh run list -R "$1" --workflow "$2" --limit 30 --json databaseId,headSha,conclusion \
    --jq '.[] | select(.conclusion == "success") | "\(.databaseId) \(.headSha)"'
}

# The run list doesn't expose workflow inputs, so the project is found in each run's log
last_frontend_deploy() {
  local id sha logs
  while read -r id sha; do
    # captured first: `grep -q` closing a pipe early would fail it under pipefail
    logs=$(gh run view "$id" -R "$frontend" --log 2>/dev/null) || continue
    if grep -q "/var/frontend/$1\b" <<<"$logs"; then
      echo "$sha"
      return
    fi
  done < <(successful_runs "$frontend" deploy-frontend.yml)
}

if [[ $mode == dry ]]; then
  echo "deploy order: ${targets[*]}"
  for t in "${targets[@]}"; do
    if [[ $t == backend ]]; then
      sha=$(successful_runs "$backend" deploy.yml | awk 'NR == 1 {print $2}')
      repo=$backend
    else
      sha=$(last_frontend_deploy "$t")
      repo=$frontend
    fi
    if [[ -z $sha ]]; then
      echo "  $t: no earlier successful deploy found"
    else
      echo "  $t: on main since the last deploy (${sha:0:8}):"
      commits=$(commits_since "$repo" "$sha")
      echo "${commits:-    nothing new}"
    fi
  done
  exit 0
fi

# ---- real run ----

# The backend deploy pulls :latest, so the image build for main must have finished
wait_for_image() {
  local deadline=$((SECONDS + timeout)) stale_until=$((SECONDS + 120))
  local head sha status conclusion
  while ((SECONDS < deadline)); do
    if head=$(gh api "repos/$backend/commits/main" --jq .sha) &&
      read -r sha status conclusion < <(gh run list -R "$backend" --workflow app.yml --branch main \
        --limit 1 --json headSha,status,conclusion \
        --jq '.[0] | "\(.headSha) \(.status) \(.conclusion)"'); then
      if [[ $sha != "$head" ]] && ((SECONDS < stale_until)); then
        log "waiting for the image build of ${head:0:8} to appear"
      elif [[ $status == completed ]]; then
        [[ $conclusion == success ]] || die "image build of ${sha:0:8} ended '$conclusion'; not deploying"
        [[ $sha == "$head" ]] || log "warning: no build for ${head:0:8}; deploying image of ${sha:0:8}"
        log "backend image ready (${sha:0:8})"
        return
      else
        log "waiting for the image build of ${sha:0:8} ($status)"
      fi
    fi
    sleep "$poll"
  done
  die "timed out waiting for the backend image build"
}

dispatch() {
  local repo=$1 workflow=$2 url id state deadline
  shift 2

  url=$(gh workflow run "$workflow" -R "$repo" --ref main "$@") ||
    die "could not start $workflow in $repo"
  id=${url##*/}
  [[ $id =~ ^[0-9]+$ ]] ||
    die "$workflow was started but gh returned no run URL; check GitHub Actions before retrying"
  log "$repo: started $url"

  # polled rather than `gh run watch`, so a network blip doesn't abort the remaining targets
  deadline=$((SECONDS + timeout))
  while ((SECONDS < deadline)); do
    sleep "$poll"
    state=$(gh run view "$id" -R "$repo" --json status,conclusion \
      --jq '"\(.status) \(.conclusion)"') || continue
    [[ $state == completed* ]] || continue
    [[ $state == 'completed success' ]] || die "$repo run $id ended '${state#completed }'"
    log "$repo: run $id succeeded"
    return
  done
  die "timed out waiting for $repo run $id; it may still be running"
}

log "deploying: ${targets[*]}"
for t in "${targets[@]}"; do
  if [[ $t == backend ]]; then
    wait_for_image
    dispatch "$backend" deploy.yml
  else
    dispatch "$frontend" deploy-frontend.yml -f "project=$t"
  fi
done
log "done: ${targets[*]}"
