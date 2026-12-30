---
name: disk-cleanup
description: Surveys disk usage on the local machine, identifies what is safe to remove (temporary folders and old Claude session scratch folders, package caches, Docker images/build cache/volumes and leftover worktree databases, old tool versions, node_modules and build output, old kernels, logs, backups, oversized files), works out what each deletion would really free and on which disk, and presents a ranked list for the user to choose from before deleting anything. Use this whenever the user asks what's eating their disk space, why disk usage is high or "soaring", how to free up space, wants to clean up their machine, mentions df/du output, a full or nearly-full disk, or asks to prune Docker/node_modules/caches/old versions/tmp. Always run the scan and present choices before deleting anything — never clean up disk space unprompted or skip straight to deletion.
---

# Disk Cleanup

A two-phase skill: **scan and report first, delete only what the user explicitly picks.** The scan phase must never delete or modify anything — it only reads. This separation exists because disk cleanup candidates are heterogeneous (some are 100% safe regenerable caches, others are project data or version-manager state the user might still need) and only the user can weigh "will I need this again" tradeoffs for their own machine.

## Phase 1: Scan

```bash
bash ~/.claude/skills/disk-cleanup/scripts/scan.sh </dev/null
```

All three scripts in `scripts/` are read-only:

- `scan.sh` prints the whole survey in one pass (about 15 seconds). It doesn't rank or judge; that's your job, because it takes reasoning the script can't do.
- `freed.sh <path>...` prints what deleting each path would really free, and the total for all of them together.
- `in-use.sh <path>...` says whether a process or container uses a path, and exits 1 if one does.

## Phase 2: Turn raw data into a ranked, judged list

**Size and disk**

- **Quote the `frees=` number, not `du`.** Bun and pnpm hard-link `node_modules` into their cache, so 8G of `node_modules` can free almost nothing while the cache stays. If only the combined total is large, offer the two as one item and say every project will need a reinstall. For a path the scan didn't measure, run `freed.sh`.
- **Say which disk each item is on** (see `DISK OVERVIEW`; Docker's root and some symlinked caches may be on another disk). Rank items on the fullest disk first.
- **Explain the big folders.** Go through `LARGEST FOLDERS PER DISK` and look into anything large that no other section covers. Mention it even if it's user data that should stay.

**In use**

- Anything under `RUNNING PROCESS PATHS`, or mounted by a container, is never a candidate, whatever its category. Run `in-use.sh` on every path before you offer it.
- Never suggest a swap file.

**By category**

- **Temporary folders:** often the biggest win. Each `/tmp/claude-*/s/<id>` is one session's scratch folder. Exclude your own, and any that `in-use.sh` reports. Look inside the large ones and say what they hold. Another Claude session may be open without holding files open, so check for recent changes too.
- **Git clones in temporary folders:** for each `UNSAVED` one, look at the diff or commits and check whether the work exists in the user's main checkout. Name the unsaved work in the report and in the option, or leave that folder out. Browser-test (`bt`) folders may hold the only cleanup script for test data.
- **Caches:** they download again when needed, so they're low-risk. List big ones separately.
- **Installed versions:** only older, inactive ones. A version is active if it is the default, is in a `.tool-versions` or `.nvmrc`, or a running process uses it (an open Claude session can still run an older version).
- **Docker:** never `docker system prune -a`. Offer build cache, unused images (0 containers) and volumes separately. The build cache can share layers with images, so say "up to". Volumes hold data: one with no container can still be a project's database, so say what it is and never call it safe.
- **Containers marked `MISSING`:** their worktree or project folder is gone. A stopped one and its volume can be offered as permanent data loss. If one is still running, only point it out and ask.
- **Build output and virtualenvs:** can be rebuilt, but not if a server runs from it or a container serves it (`dist` often is).
- **Git worktrees:** use `git worktree remove`, and only if clean and pushed.
- **Kernels:** never the running one. Removing old ones goes through `apt`, and keeping one older kernel as a fallback is sensible.
- **Logs:** use `journalctl --vacuum-time`. For a deleted file still held open, name the process that needs restarting; don't restart it yourself.
- **Backups and archives:** user data that can't be recreated. Report the count, dates and size, and let the user raise it. Never delete by pattern without listing the files.
- **Single large files:** a safety net. Find out what a file is before suggesting it.

For each candidate, note what it is, what it frees, which disk, one line on why it's safe (or the caveat), and the exact command.

## Phase 3: Present the report, then let the user choose

First, show the headline numbers from the `DISK OVERVIEW` section (used/total/percent/free) as context.

Then present the candidates as prose or a table, **ranked biggest-reclaimable-first**. Add a short "leave alone" list for things that look big but shouldn't go, with the reason. Do this as a plain report — do not execute anything yet.

Then use `AskUserQuestion` with `multiSelect: true` to let the user pick which categories/items to actually clean. Put the size in each option's label or description so the choice is informed, e.g.:

- "Docker build cache — 803M, fully regenerable"
- "Old Claude CLI versions (2.1.218, 2.1.219) — 530M, not the active version"
- "octo-stalker node_modules — 577M, idle (no running process)"

If there are more than 4 distinct candidates (AskUserQuestion caps at 4 options per question), ask one question per disk, or group closely-related small items into one option (e.g. "misc package caches — npm+pip+bun, 310M total") rather than truncating the list, and mention in your prose report what got grouped.

## Phase 4: Execute only what was selected

For each selected item, run the specific, targeted command for that exact item — never a broader sweep than what was chosen:

- Use `/bin/rm -rf <exact-path>` (not bare `rm`) for filesystem deletions, so an interactive-confirmation shell alias doesn't silently hang the command. This does not change the safety bar — it's still one targeted path per command, confirmed by the user's selection, never a wildcard or directory the user didn't see itemized.
- Git worktree: `git worktree remove <path>`, without `--force`.
- Docker: `docker image prune` / `docker rmi <specific image>` / `docker builder prune -af` / `docker volume rm <specific volume>` — matching exactly the line item the user picked, not `docker system prune -a`.
- nvm: `nvm uninstall <version>`.
- asdf: `asdf uninstall <plugin> <version>`.
- Journal: `journalctl --vacuum-time=<N>d`.

A question the user left unanswered means delete nothing from it.

Check again right before each delete, because something may have started using the path since the scan:

```bash
in-use.sh <path> && /bin/rm -rf -- <path>
```

Don't write your own check with `pgrep -f` or `/proc/*/cmdline`: it matches the shell running the check and wrongly reports the path as in use.

## Phase 5: Report results

Show `df -h` before/after and the total space reclaimed, plus a one-line summary of what was removed per category. If something in the selection failed (e.g. Docker image still referenced by a container that started mid-session), say so explicitly rather than silently skipping it.
