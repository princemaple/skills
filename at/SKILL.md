---
name: at
description: Schedule something to run later on this machine, using the local `at` queue so it runs without any session open. Includes a songri-desk deploy preset. Use for `/at <time> deploy [targets]`, `/at <time> <any task or command>`, `/at list`, `/at cancel <n>`, and whenever the user asks to do something at a specific time or after a delay ("deploy at 9pm", "tonight run the cleanup", "in 2 hours check CI", "what's queued", "cancel that job", "did the scheduled job run"). Not for recurring schedules or cloud agents.
argument-hint: "<time> deploy [targets] | <time> <task> | list | cancel <n> | show <n>"
---

# at

One-off jobs on the local `atd` queue. They run with no session open, as long as the machine is
on. All scripts are in `scripts/` next to this file.

## Time

The user gives times in **Asia/Shanghai** and the machine clock is UTC, so never call `at`
directly. `scripts/schedule.sh` converts. It accepts `9pm`, `21:30`, `tomorrow 9am`,
`2026-12-03 14:00`, `in 30m`, `+2h`. Translate anything looser ("tonight at 9", "next Friday
morning") into one of these, and ask only if the meaning is really unclear. A bare clock time that
has passed means tomorrow. Set `AT_TZ` if the user names another zone.

Check a time with `schedule.sh when "<time>"`. Always report the resolved date and time back.

## Commands

| Request | Run |
|---|---|
| `/at list` | `schedule.sh list` |
| `/at cancel 3` | `schedule.sh cancel 3` |
| `/at show 3`, "did it run" | `schedule.sh show 3`, or `schedule.sh history` |
| `/at <time> deploy ...` | the deploy preset below |
| `/at <time> <anything else>` | a task below |

## Deploy preset

    schedule.sh add --when "<time>" --name deploy-purchase --deploy backend purchase

Targets are `backend` and any frontend project name. The job deploys the backend first (after
waiting for the image build on `main`), then each project in turn, and stops at the first failure.
It deploys whatever is on `main` **when it runs**, not when it was queued.

1. **Targets.** If the user named none, propose them from what was changed in this session or is
   waiting on `main`, and ask. The job must never guess.
2. **Preview.** `deploy.sh --dry-run <targets>` lists the commits that would ship (it reads run
   logs, so allow a few minutes). Show them, including other people's changes.
3. **Backend approval.** If `backend` is the *only* target, the user's `/at` command is the
   approval: show the preview from step 2 and queue it in the same turn, without asking again.
   If `backend` is mixed with other targets, get an explicit yes to the time, targets and commits
   before queuing; that yes covers the run, since nobody is there to ask later. Frontend-only
   deploys the user asked for can be queued straight away.
4. Queue, then report job number, time, order and how to cancel.

For a project other than songri-desk, this preset doesn't apply: find that project's deploy
command, show it, and queue it as a shell task.

Never run `deploy.sh` without `--check` or `--dry-run` to test it: that deploys to production.

## Tasks

Decide now, while the user can still answer, what will run.

**Fixed command** (preferred: predictable and reviewable). Use it whenever the task can be written
as shell:

    schedule.sh add --when "<time>" --name clear-tmp --cwd /path --shell '<command>'

The command runs with `bash -e -o pipefail`, with the current `PATH` but none of the session's
environment variables.

**Needs judgement** (read results, decide, write something). Write a prompt to a file in the
scratchpad, then:

    schedule.sh add --when "<time>" --name check-ci --cwd /path --prompt-file <file>

This starts a fresh headless Claude (`--permission-mode auto`, budget $5, override with
`AT_CLAUDE_BUDGET_USD`). It knows nothing about this conversation, so the prompt must stand alone:
goal, paths, repos, what counts as done, and what it must not touch.

Headless Claude depends on a login that can expire. `claude setup-token` makes a long-lived token;
the user can put `CLAUDE_CODE_OAUTH_TOKEN=...` in `~/.config/at-skill/env` (mode 600). Mention this
when queuing a prompt job more than a day ahead, or if a run fails to sign in. The user creates
that file; don't ask them to paste the token into the chat.

Get a yes before queuing anything destructive or outward-facing (deploys, pushes, deletes, sending
messages), stating the exact command or prompt. Never put secrets in a command or prompt. The one exception is the backend-only deploy preset above, where the `/at` command itself is the approval.

## After queuing

Report the job number, resolved time, what will run, and `/at cancel <n>`. Output goes to `log` in
the job's directory under `~/.local/state/at-jobs/`. Nothing notifies the user when a task ends
(the songri-desk deploy workflows send their own Telegram messages), so say that for task jobs.
A job missed because the machine was off runs when `atd` next starts, which may be much later.
