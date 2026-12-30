---
name: branch-cleanup
description: "Clean up merged git branches (local and remote) across one or more repositories. Use when the user asks to clean up branches, delete merged branches, prune stale branches, or tidy up repos. Trigger phrases: 'cleanup branches', 'delete merged branches', 'prune branches', 'clean up repos'."
---

# Branch Cleanup

Clean up merged local and remote branches across multiple git repositories.

## Workflow

1. Parse repo names/paths from the user's request. Repos are typically subdirectories under the current working directory.
2. Run `scripts/cleanup_branches.sh` for each repo in parallel:
   ```bash
   bash <skill-path>/scripts/cleanup_branches.sh /path/to/repo
   ```
3. Report a summary table of what was deleted and kept per repo.

## What the script does

For each repo it runs `git fetch --prune`, then looks at every local branch. A branch is deleted only if its work is provably merged:

- its tip is part of the head of a merged PR of that name, or
- every one of its commits is already in the default branch (and it has no merge commits of its own).

The remote branch is deleted too, but only when a merged PR covers what is on it.

Kept, with the reason printed: branches checked out anywhere (including worktrees), branches with an open PR, and anything not provably merged. A missing remote is not evidence of a merge. Do not force-delete a kept branch unless the user asks for that branch.

Remote-only branches are not touched. Protected branches (never deleted): `main`, `master`, `develop`, `staging`, `production`.

## Dry run

Add `--dry-run` as second argument to preview without deleting:
```bash
bash <skill-path>/scripts/cleanup_branches.sh /path/to/repo --dry-run
```

## Prerequisites

- `git` and `gh` CLI must be available and authenticated
