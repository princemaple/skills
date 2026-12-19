#!/usr/bin/env bash
# Runs a scheduled natural-language task with headless Claude Code.
set -euo pipefail

rules="You are running unattended as a scheduled job: nobody can answer questions or approve \
anything. Do only the task in the prompt. Do not deploy to production, push, or delete anything \
unless the task explicitly asks for it. If you are blocked or something looks different from what \
the task assumes, stop and say why. End with a short report of what you did and what you did not."

exec claude -p "$(<"${1:?prompt file}")" \
  --permission-mode auto \
  --max-budget-usd "${AT_CLAUDE_BUDGET_USD:-5}" \
  --append-system-prompt "$rules" </dev/null
