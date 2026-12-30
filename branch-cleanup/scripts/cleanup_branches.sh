#!/usr/bin/env bash
# Cleanup merged branches (local + remote) for a git repo.
# Usage: cleanup_branches.sh <repo-path> [--dry-run]
#
# A branch is deleted only when its work is provably merged. A missing remote
# proves nothing: the branch may never have been pushed.

set -euo pipefail

REPO="$1"
DRY_RUN="${2:-}"
PROTECTED="^(main|master|develop|staging|production)$"

if [[ -n "$DRY_RUN" && "$DRY_RUN" != "--dry-run" ]]; then
  echo "Unknown option: $DRY_RUN" >&2
  exit 2
fi

cd "$REPO"
echo "=== $(basename "$PWD") ==="

git fetch --prune --quiet

BASE=$(git symbolic-ref --quiet --short refs/remotes/origin/HEAD || echo origin/main)
git rev-parse --verify --quiet "$BASE^{commit}" >/dev/null || { echo "  No base branch $BASE" >&2; exit 1; }

# Is $1 part of the head of some merged PR named $2?
in_merged_pr() {
  local sha=$1 number oid
  while read -r number oid; do
    [[ -n "$oid" ]] || continue
    # The PR head may hold commits pushed from elsewhere that were never fetched
    git cat-file -e "$oid^{commit}" 2>/dev/null || git fetch --quiet origin "pull/$number/head" 2>/dev/null || true
    if git merge-base --is-ancestor "$sha" "$oid" 2>/dev/null; then
      PR=$number
      return 0
    fi
  done <<< "$(gh pr list --state merged --head "$2" --limit 20 --json number,headRefOid --jq '.[] | "\(.number) \(.headRefOid)"')"
  return 1
}

# Is every commit of $1 already in the base branch, as itself or as an equal patch?
in_base() {
  # git cherry skips merge commits, which can carry changes of their own
  [[ -z "$(git rev-list --merges "$BASE..$1")" ]] || return 1
  ! git cherry "$BASE" "$1" | grep -q '^+'
}

DELETED_LOCAL=0
DELETED_REMOTE=0
KEPT=0

keep() {
  echo "  Keeping '$1' ($2)"
  KEPT=$((KEPT + 1))
}

while IFS='|' read -r branch worktree; do
  [[ "$branch" =~ $PROTECTED || "$branch" == "${BASE#origin/}" ]] && continue

  if [[ -n "$worktree" ]]; then
    keep "$branch" "checked out in $worktree"
    continue
  fi

  if ! open=$(gh pr list --state open --head "$branch" --json number --jq 'length'); then
    keep "$branch" "could not query GitHub"
    continue
  fi
  if [[ "$open" != "0" ]]; then
    keep "$branch" "open PR"
    continue
  fi

  tip=$(git rev-parse "refs/heads/$branch")
  remote_tip=$(git rev-parse --verify --quiet "refs/remotes/origin/$branch" || true)

  PR=""
  if in_merged_pr "$tip" "$branch"; then
    reason="merged in PR #$PR"
  elif in_base "refs/heads/$branch"; then
    reason="all commits in $BASE"
  else
    keep "$branch" "has commits not known to be merged"
    continue
  fi

  # The remote goes only with a merged PR that covers what is on it
  delete_remote=false
  if [[ -n "$remote_tip" ]]; then
    if ! in_merged_pr "$remote_tip" "$branch"; then
      keep "$branch" "remote branch is not covered by a merged PR"
      continue
    fi
    delete_remote=true
  fi

  where="local"
  $delete_remote && where="local + remote"
  echo "  Deleting '$branch' $where, was ${tip:0:8} ($reason)"

  if [[ -z "$DRY_RUN" ]]; then
    if $delete_remote; then
      # The lease refuses the delete if someone pushed since the check
      if ! git push --quiet --force-with-lease="$branch:$remote_tip" origin ":$branch"; then
        keep "$branch" "remote delete failed"
        continue
      fi
    fi
    git branch --quiet -D "$branch"
  fi

  DELETED_LOCAL=$((DELETED_LOCAL + 1))
  if $delete_remote; then DELETED_REMOTE=$((DELETED_REMOTE + 1)); fi
done < <(git for-each-ref --format='%(refname:short)|%(worktreepath)' refs/heads)

echo ""
verb="Deleted"
[[ -n "$DRY_RUN" ]] && verb="Would delete"
echo "  $verb: $DELETED_LOCAL local, $DELETED_REMOTE remote"
echo "  Kept: $KEPT"
